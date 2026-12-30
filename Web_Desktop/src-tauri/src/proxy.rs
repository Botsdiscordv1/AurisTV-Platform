//! Proxy local HTTP del escritorio (sección 6 del plan).
//!
//! - Escucha en `127.0.0.1:0` (solo IPv4 loopback).
//! - Token por ejecución en `?_t=` o cabecera `X-Auris-Token`.
//! - CORS solo para el origen exacto de la app.
//! - Ruta `/p/<scheme>/<host[:puerto]>/<ruta>?<query>`.
//! - Allowlist fija (backend) + dinámica (`register_media_host`).
//! - Bloqueo de IP privadas/loopback/link-local (literal y por DNS).
//! - Streaming sin buffers (SSE y rangos), redirecciones hasta 8.

use std::collections::HashMap;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use axum::body::{Body, Bytes};
use axum::extract::{Request, State};
use axum::http::{header, HeaderMap, HeaderName, HeaderValue, Method, StatusCode, Uri};
use axum::response::Response;
use axum::Router;
use reqwest::dns::{Name, Resolve, Resolving};
use reqwest::{redirect::Policy, Client, Url};

use crate::state::{self, ProxyState, APP_ORIGIN, DEFAULT_USER_AGENT};

const MAX_REDIRECTS: usize = 8;
const MAX_BODY_BYTES: usize = 2 * 1024 * 1024;
const MAX_ALLORIGINS_BYTES: usize = 1024 * 1024;
const CONNECT_TIMEOUT_SECS: u64 = 20;

/// Cabeceras del cliente que nunca se reenvían al upstream.
const SKIP_REQUEST_HEADERS: [&str; 16] = [
    "host",
    "origin",
    "referer",
    "cookie",
    "connection",
    "content-length",
    "accept-encoding",
    "x-auris-token",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "proxy-connection",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
];

/// Cabeceras de respuesta que se copian de extremo a extremo.
const COPY_RESPONSE_HEADERS: [&str; 10] = [
    "content-type",
    "content-length",
    "content-range",
    "accept-ranges",
    "content-disposition",
    "cache-control",
    "etag",
    "last-modified",
    "date",
    "location",
];

const EXPOSE_HEADERS: &str = "content-length, content-range, accept-ranges, content-disposition, etag, last-modified, cache-control, date";
const ALLOW_METHODS: &str = "GET, HEAD, POST, PUT, DELETE, OPTIONS";

#[derive(Clone)]
struct Ctx {
    state: Arc<ProxyState>,
    client: Client,
}

/// Router axum del proxy con su estado.
pub fn router(state: Arc<ProxyState>) -> Router {
    let client = build_client(&state);
    Router::new()
        .route("/allorigins", axum::routing::any(handle_allorigins))
        .fallback(handle)
        .with_state(Ctx { state, client })
}

fn build_client(state: &ProxyState) -> Client {
    Client::builder()
        .redirect(Policy::none())
        .connect_timeout(Duration::from_secs(CONNECT_TIMEOUT_SECS))
        .no_proxy()
        .dns_resolver(Arc::new(SafeResolver {
            allow_loopback: state.allow_loopback(),
        }))
        .build()
        .expect("no se pudo crear el cliente HTTP del proxy")
}

/// Arranca el proxy en `127.0.0.1:0` y devuelve el puerto y la tarea del servidor.
pub async fn start(state: Arc<ProxyState>) -> io::Result<(u16, tokio::task::JoinHandle<()>)> {
    let listener = tokio::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let port = listener.local_addr()?.port();
    let app = router(state);
    let task = tokio::spawn(async move {
        if let Err(err) = axum::serve(listener, app).await {
            eprintln!("[proxy] servidor detenido: {err}");
        }
    });
    Ok((port, task))
}

async fn handle(State(ctx): State<Ctx>, req: Request) -> Response {
    let (parts, body) = req.into_parts();
    let origin_ok = single_origin(&parts.headers) == Some(APP_ORIGIN);

    // Token obligatorio, también en OPTIONS.
    if !token_valid(&ctx.state, &parts.uri, &parts.headers) {
        return error_response(StatusCode::FORBIDDEN, "forbidden", origin_ok);
    }
    if parts.method == Method::OPTIONS {
        return preflight_response(&parts.headers, origin_ok);
    }

    let target = match parse_target(&parts.uri) {
        Ok(target) => target,
        Err(code) => return error_response(StatusCode::BAD_REQUEST, code, origin_ok),
    };
    if let Some(ip) = literal_ip(&target.host) {
        if is_blocked_ip(ip) && !ctx.state.allow_loopback() {
            return error_response(StatusCode::FORBIDDEN, "blocked_host", origin_ok);
        }
    }
    if !ctx
        .state
        .is_host_allowed(&target.scheme, &target.host, target.port)
    {
        return error_response(StatusCode::FORBIDDEN, "host_not_allowed", origin_ok);
    }

    if let Some(len) = parts
        .headers
        .get(header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.trim().parse::<u64>().ok())
    {
        if len > MAX_BODY_BYTES as u64 {
            return error_response(StatusCode::PAYLOAD_TOO_LARGE, "body_too_large", origin_ok);
        }
    }
    let req_bytes = match axum::body::to_bytes(body, MAX_BODY_BYTES).await {
        Ok(bytes) => bytes,
        Err(_) => return error_response(StatusCode::PAYLOAD_TOO_LARGE, "body_too_large", origin_ok),
    };

    let client_sse = wants_event_stream(&parts.headers);
    let client_headers = base_client_headers(&parts.headers);
    let initial_scheme = target.scheme.clone();
    let initial_host = target.host.clone();
    let initial_port = target.port;

    let mut method = parts.method.clone();
    let mut body_bytes = req_bytes;
    let mut current = target;
    let mut redirects = 0usize;

    let upstream = loop {
        let mut hop_base = client_headers.clone();
        let left_origin_host = current.scheme != initial_scheme
            || current.host != initial_host
            || current.port != initial_port;
        if left_origin_host {
            hop_base.remove(header::AUTHORIZATION);
            hop_base.remove(header::COOKIE);
        }
        let injected = ctx
            .state
            .headers_for(&current.scheme, &current.host, current.port);
        let hop_headers = apply_host_headers(&hop_base, injected.as_ref());

        let mut request = ctx
            .client
            .request(method.clone(), current.url.clone())
            .headers(hop_headers);
        if !body_bytes.is_empty() {
            request = request.body(body_bytes.clone());
        }
        let resp = match request.send().await {
            Ok(resp) => resp,
            Err(err) => return upstream_error(&err, origin_ok),
        };

        if !resp.status().is_redirection() {
            break resp;
        }
        let Some(location) = resp
            .headers()
            .get(header::LOCATION)
            .and_then(|v| v.to_str().ok())
        else {
            break resp;
        };
        if redirects >= MAX_REDIRECTS {
            return error_response(StatusCode::BAD_GATEWAY, "too_many_redirects", origin_ok);
        }
        let Ok(next_url) = current.url.join(location) else {
            return error_response(StatusCode::BAD_GATEWAY, "bad_redirect", origin_ok);
        };
        let next_scheme = next_url.scheme().to_ascii_lowercase();
        if next_scheme != "http" && next_scheme != "https" {
            return error_response(StatusCode::BAD_GATEWAY, "bad_redirect", origin_ok);
        }
        if !next_url.username().is_empty() || next_url.password().is_some() {
            return error_response(StatusCode::BAD_GATEWAY, "bad_redirect", origin_ok);
        }
        let Some(next_host) = state::normalized_host(&next_url) else {
            return error_response(StatusCode::BAD_GATEWAY, "bad_redirect", origin_ok);
        };
        let Some(next_port) = next_url.port_or_known_default() else {
            return error_response(StatusCode::BAD_GATEWAY, "bad_redirect", origin_ok);
        };
        if let Some(ip) = literal_ip(&next_host) {
            if is_blocked_ip(ip) && !ctx.state.allow_loopback() {
                return error_response(StatusCode::FORBIDDEN, "blocked_host", origin_ok);
            }
        }

        let status_code = resp.status().as_u16();
        if matches!(status_code, 301 | 302 | 303) && method != Method::GET && method != Method::HEAD
        {
            method = Method::GET;
            body_bytes = Bytes::new();
        }
        redirects += 1;
        current = Target {
            scheme: next_scheme,
            host: next_host,
            port: next_port,
            url: next_url,
        };
    };

    eprintln!(
        "[proxy] {} {}:{} -> {}",
        parts.method,
        initial_host,
        initial_port,
        upstream.status().as_u16()
    );
    relay_response(upstream, origin_ok, client_sse)
}

/// Objetivo upstream ya normalizado.
#[derive(Debug)]
struct Target {
    scheme: String,
    host: String,
    port: u16,
    url: Url,
}

/// Parsea `/p/<scheme>/<host[:puerto]>/<ruta>?<query>` y quita `_t` de la query.
fn parse_target(uri: &Uri) -> Result<Target, &'static str> {
    let raw_path = uri.path();
    let rest = raw_path.strip_prefix("/p/").ok_or("not_found")?;
    let (scheme_raw, after) = rest.split_once('/').ok_or("bad_path")?;
    let scheme = scheme_raw.to_ascii_lowercase();
    if scheme != "http" && scheme != "https" {
        return Err("unsupported_scheme");
    }
    let (authority, path) = match after.split_once('/') {
        Some((authority, rest_path)) => (authority, format!("/{rest_path}")),
        None => (after, "/".to_string()),
    };
    if authority.is_empty()
        || authority.contains('@')
        || authority.contains('?')
        || authority.contains('#')
        || authority.contains(' ')
        || path.contains('#')
    {
        return Err("bad_path");
    }
    let base = Url::parse(&format!("{scheme}://{authority}/")).map_err(|_| "bad_path")?;
    if base.query().is_some() || base.fragment().is_some() {
        return Err("bad_path");
    }
    let host = state::normalized_host(&base).ok_or("bad_path")?;
    let port = base.port_or_known_default().ok_or("bad_path")?;
    let host_display = if host.contains(':') {
        format!("[{host}]")
    } else {
        host.clone()
    };

    let mut url_str = format!("{scheme}://{host_display}:{port}{path}");
    if let Some(query) = uri.query().and_then(forward_query) {
        url_str.push('?');
        url_str.push_str(&query);
    }
    let url = Url::parse(&url_str).map_err(|_| "bad_path")?;
    Ok(Target {
        scheme,
        host,
        port,
        url,
    })
}

/// Query a reenviar: se conserva el orden y se elimina cualquier `_t`.
fn forward_query(raw: &str) -> Option<String> {
    let kept: Vec<&str> = raw
        .split('&')
        .filter(|segment| {
            let key = segment.split('=').next().unwrap_or("");
            !segment.is_empty() && key != "_t"
        })
        .collect();
    if kept.is_empty() {
        None
    } else {
        Some(kept.join("&"))
    }
}

/// Devuelve el `Origin` solo si hay exactamente uno (varios `Origin` es inválido).
fn single_origin(headers: &HeaderMap) -> Option<&str> {
    let mut values = headers.get_all(header::ORIGIN).iter();
    let first = values.next()?.to_str().ok()?;
    if values.next().is_some() {
        return None;
    }
    Some(first)
}

fn token_valid(state: &ProxyState, uri: &Uri, headers: &HeaderMap) -> bool {
    let expected = state.token().as_bytes();
    if let Some(query) = uri.query() {
        for segment in query.split('&') {
            if let Some(value) = segment.strip_prefix("_t=") {
                if constant_time_eq(value.as_bytes(), expected) {
                    return true;
                }
            }
        }
    }
    if let Some(value) = headers
        .get("x-auris-token")
        .and_then(|v| v.to_str().ok())
    {
        if constant_time_eq(value.as_bytes(), expected) {
            return true;
        }
    }
    false
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn wants_event_stream(headers: &HeaderMap) -> bool {
    headers
        .get(header::ACCEPT)
        .and_then(|v| v.to_str().ok())
        .map(|accept| accept.to_ascii_lowercase().contains("text/event-stream"))
        .unwrap_or(false)
}

/// Cabeceras de extremo a extremo del cliente, sin las excluidas.
fn base_client_headers(incoming: &HeaderMap) -> HeaderMap {
    let mut out = HeaderMap::new();
    for (name, value) in incoming.iter() {
        let lower = name.as_str().to_ascii_lowercase();
        if SKIP_REQUEST_HEADERS.contains(&lower.as_str()) {
            continue;
        }
        out.append(name.clone(), value.clone());
    }
    out
}

/// Cabeceras de un salto: base del cliente + cabeceras inyectadas del host + UA.
fn apply_host_headers(
    base: &HeaderMap,
    injected: Option<&HashMap<String, String>>,
) -> HeaderMap {
    let mut out = base.clone();
    out.remove(header::USER_AGENT);
    out.insert(header::ACCEPT_ENCODING, HeaderValue::from_static("identity"));
    if let Some(map) = injected {
        for (name, value) in map {
            if !state::is_injectable_header(name) {
                continue;
            }
            let Ok(header_name) = HeaderName::from_bytes(name.as_bytes()) else {
                continue;
            };
            let Ok(header_value) = HeaderValue::from_str(value) else {
                continue;
            };
            out.insert(header_name, header_value);
        }
    }
    if !out.contains_key(header::USER_AGENT) {
        out.insert(
            header::USER_AGENT,
            HeaderValue::from_static(DEFAULT_USER_AGENT),
        );
    }
    out
}

fn relay_response(upstream: reqwest::Response, origin_ok: bool, client_sse: bool) -> Response {
    let status =
        StatusCode::from_u16(upstream.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY);
    let mut headers = HeaderMap::new();
    {
        let up_headers = upstream.headers();
        for name in COPY_RESPONSE_HEADERS {
            if let Some(value) = up_headers.get(name) {
                headers.insert(HeaderName::from_static(name), value.clone());
            }
        }
        let upstream_ct = up_headers
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_ascii_lowercase();
        let is_sse = upstream_ct.starts_with("text/event-stream")
            || (client_sse && status.is_success());
        if is_sse {
            headers.remove(header::CONTENT_LENGTH);
            headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-cache"));
            headers.insert(
                HeaderName::from_static("x-accel-buffering"),
                HeaderValue::from_static("no"),
            );
        }
    }
    add_cors(&mut headers, origin_ok);
    if origin_ok {
        headers.insert(
            HeaderName::from_static("access-control-expose-headers"),
            HeaderValue::from_static(EXPOSE_HEADERS),
        );
    }
    let mut response = Response::new(Body::from_stream(upstream.bytes_stream()));
    *response.status_mut() = status;
    *response.headers_mut() = headers;
    response
}

fn add_cors(headers: &mut HeaderMap, origin_ok: bool) {
    headers.append(header::VARY, HeaderValue::from_static("Origin"));
    if origin_ok {
        headers.insert(
            header::ACCESS_CONTROL_ALLOW_ORIGIN,
            HeaderValue::from_static(APP_ORIGIN),
        );
    }
}

fn preflight_response(request_headers: &HeaderMap, origin_ok: bool) -> Response {
    let mut response = Response::new(Body::empty());
    *response.status_mut() = StatusCode::NO_CONTENT;
    let headers = response.headers_mut();
    add_cors(headers, origin_ok);
    if origin_ok {
        headers.insert(
            header::ACCESS_CONTROL_ALLOW_METHODS,
            HeaderValue::from_static(ALLOW_METHODS),
        );
        headers.insert(
            header::ACCESS_CONTROL_MAX_AGE,
            HeaderValue::from_static("600"),
        );
        if let Some(requested) = request_headers.get(header::ACCESS_CONTROL_REQUEST_HEADERS) {
            if let Ok(value) = HeaderValue::from_bytes(requested.as_bytes()) {
                headers.insert(header::ACCESS_CONTROL_ALLOW_HEADERS, value);
            }
        }
    }
    response
}

fn error_response(status: StatusCode, code: &str, origin_ok: bool) -> Response {
    let body = serde_json::json!({ "error": code }).to_string();
    let mut response = Response::new(Body::from(body));
    *response.status_mut() = status;
    response
        .headers_mut()
        .insert(header::CONTENT_TYPE, HeaderValue::from_static("application/json"));
    add_cors(response.headers_mut(), origin_ok);
    response
}

fn upstream_error(err: &reqwest::Error, origin_ok: bool) -> Response {
    if err.is_timeout() {
        error_response(StatusCode::GATEWAY_TIMEOUT, "upstream_timeout", origin_ok)
    } else {
        error_response(StatusCode::BAD_GATEWAY, "upstream_error", origin_ok)
    }
}

/// `/allorigins?url=...`: equivalente local de AllOrigins para el intercambio de
/// token de AniList (el endpoint real no da CORS y AllOrigins está caído).
/// Devuelve `{ "contents": "<cuerpo>" }` igual que `api.allorigins.win/get`.
async fn handle_allorigins(State(ctx): State<Ctx>, req: Request) -> Response {
    let (parts, _body) = req.into_parts();
    let origin_ok = single_origin(&parts.headers) == Some(APP_ORIGIN);

    if !token_valid(&ctx.state, &parts.uri, &parts.headers) {
        return error_response(StatusCode::FORBIDDEN, "forbidden", origin_ok);
    }
    if parts.method == Method::OPTIONS {
        return preflight_response(&parts.headers, origin_ok);
    }
    if parts.method != Method::GET && parts.method != Method::HEAD {
        return error_response(StatusCode::METHOD_NOT_ALLOWED, "method_not_allowed", origin_ok);
    }

    let Some(raw_target) = query_param(&parts.uri, "url").filter(|v| !v.is_empty()) else {
        return error_response(StatusCode::BAD_REQUEST, "missing_url", origin_ok);
    };
    let Ok(target) = Url::parse(&raw_target) else {
        return error_response(StatusCode::BAD_REQUEST, "invalid_url", origin_ok);
    };
    let scheme = target.scheme();
    if scheme != "http" && scheme != "https" {
        return error_response(StatusCode::BAD_REQUEST, "unsupported_scheme", origin_ok);
    }
    let Some(host) = state::normalized_host(&target) else {
        return error_response(StatusCode::BAD_REQUEST, "invalid_url", origin_ok);
    };
    if let Some(ip) = literal_ip(&host) {
        if is_blocked_ip(ip) && !ctx.state.allow_loopback() {
            return error_response(StatusCode::FORBIDDEN, "blocked_host", origin_ok);
        }
    }
    if !ctx.state.allow_loopback() && !is_allorigins_target(&host, target.path()) {
        return error_response(StatusCode::FORBIDDEN, "host_not_allowed", origin_ok);
    }

    let upstream = match ctx
        .client
        .get(target.clone())
        .header(header::ACCEPT, HeaderValue::from_static("application/json"))
        .header(header::ACCEPT_ENCODING, HeaderValue::from_static("identity"))
        .header(header::USER_AGENT, HeaderValue::from_static(DEFAULT_USER_AGENT))
        .send()
        .await
    {
        Ok(resp) => resp,
        Err(err) => return upstream_error(&err, origin_ok),
    };
    let bytes = match upstream.bytes().await {
        Ok(bytes) => bytes,
        Err(err) => return upstream_error(&err, origin_ok),
    };
    if bytes.len() > MAX_ALLORIGINS_BYTES {
        return error_response(StatusCode::BAD_GATEWAY, "upstream_too_large", origin_ok);
    }
    eprintln!("[proxy] GET {host} (allorigins) -> {}", bytes.len());

    let body = serde_json::json!({ "contents": String::from_utf8_lossy(&bytes) }).to_string();
    let mut response = Response::new(Body::from(body));
    *response.status_mut() = StatusCode::OK;
    response
        .headers_mut()
        .insert(header::CONTENT_TYPE, HeaderValue::from_static("application/json"));
    add_cors(response.headers_mut(), origin_ok);
    response
}

/// Hosts permitidos como destino de `/allorigins` (intercambio de token OAuth).
fn is_allorigins_target(host: &str, path: &str) -> bool {
    (host == "anilist.co" && path.starts_with("/api/v2/oauth/"))
        || ((host == "api.simkl.com" || host == "simkl.com") && path.starts_with("/oauth/"))
}

/// Parámetro de query ya decodificado (p. ej. `url`).
fn query_param(uri: &Uri, name: &str) -> Option<String> {
    let raw = uri.path_and_query()?.as_str();
    let parsed = Url::parse(&format!("http://local{raw}")).ok()?;
    parsed
        .query_pairs()
        .find(|(key, _)| key == name)
        .map(|(_, value)| value.into_owned())
}

fn literal_ip(host: &str) -> Option<IpAddr> {
    host.parse::<IpAddr>().ok()
}

/// IP privadas, loopback, link-local, CGNAT, documentación, reservadas y multicast.
fn is_blocked_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_blocked_v4(v4),
        IpAddr::V6(v6) => is_blocked_v6(v6),
    }
}

fn is_blocked_v4(v4: Ipv4Addr) -> bool {
    let octets = v4.octets();
    v4.is_loopback()
        || v4.is_private()
        || v4.is_link_local()
        || v4.is_unspecified()
        || v4.is_broadcast()
        || v4.is_multicast()
        || v4.is_documentation()
        || octets[0] == 0
        || (octets[0] == 100 && (octets[1] & 0xc0) == 64)
        || octets[0] >= 240
}

fn is_blocked_v6(v6: Ipv6Addr) -> bool {
    if let Some(v4) = v6.to_ipv4_mapped() {
        return is_blocked_v4(v4);
    }
    let segments = v6.segments();
    v6.is_loopback()
        || v6.is_unspecified()
        || v6.is_multicast()
        || (segments[0] & 0xfe00) == 0xfc00 // unique local fc00::/7
        || (segments[0] & 0xffc0) == 0xfe80 // link-local fe80::/10
        || (segments[0] & 0xffc0) == 0xfec0 // site-local fec0::/10
}

/// Resolver DNS propio: resuelve el host y descarta IP bloqueadas antes de conectar
/// (protege contra DNS rebinding). En pruebas (`allow_loopback`) no filtra.
struct SafeResolver {
    allow_loopback: bool,
}

impl Resolve for SafeResolver {
    fn resolve(&self, name: Name) -> Resolving {
        let host = name.as_str().to_owned();
        let allow_loopback = self.allow_loopback;
        Box::pin(async move {
            let mut addrs: Vec<SocketAddr> = Vec::new();
            if let Ok(ip) = host.parse::<IpAddr>() {
                if allow_loopback || !is_blocked_ip(ip) {
                    addrs.push(SocketAddr::new(ip, 0));
                }
            } else {
                let resolved = tokio::net::lookup_host((host.as_str(), 0))
                    .await
                    .map_err(|err| Box::new(err) as Box<dyn std::error::Error + Send + Sync>)?;
                for addr in resolved {
                    let ip = addr.ip();
                    if allow_loopback || !is_blocked_ip(ip) {
                        addrs.push(SocketAddr::new(ip, 0));
                    }
                }
            }
            if addrs.is_empty() {
                return Err(Box::new(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "host resuelve a una IP bloqueada",
                )) as Box<dyn std::error::Error + Send + Sync>);
            }
            Ok(Box::new(addrs.into_iter()) as Box<dyn Iterator<Item = SocketAddr> + Send>)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Mutex;
    use std::time::Instant;

    use axum::extract::Path as AxumPath;
    use axum::routing::any;
    use axum::Router;
    use futures_util::stream;
    use tokio::task::JoinHandle;

    // ---------- Pruebas unitarias de parseo / allowlist ----------

    fn parse(raw: &str) -> Result<Target, &'static str> {
        parse_target(&raw.parse::<Uri>().unwrap())
    }

    #[test]
    fn parse_target_builds_upstream_url_and_strips_token() {
        let target = parse("/p/https/cdn.example/a/master.m3u8?k=1&_t=secret&b=2").unwrap();
        assert_eq!(target.scheme, "https");
        assert_eq!(target.host, "cdn.example");
        assert_eq!(target.port, 443);
        assert_eq!(target.url.path(), "/a/master.m3u8");
        assert_eq!(target.url.query(), Some("k=1&b=2"));
        assert!(!target.url.as_str().contains("_t="));
        assert!(!target.url.as_str().contains("secret"));
    }

    #[test]
    fn parse_target_handles_host_with_port_and_bare_host() {
        let target = parse("/p/http/127.0.0.1:8080/x/y.ts").unwrap();
        assert_eq!(target.scheme, "http");
        assert_eq!(target.host, "127.0.0.1");
        assert_eq!(target.port, 8080);
        assert_eq!(target.url.path(), "/x/y.ts");

        let target = parse("/p/https/cdn.example").unwrap();
        assert_eq!(target.url.path(), "/");
        assert_eq!(target.url.query(), None);
    }

    #[test]
    fn parse_target_drops_only_token_query() {
        let target = parse("/p/https/cdn.example/a?x=1&_t=abc").unwrap();
        assert_eq!(target.url.query(), Some("x=1"));
        let target = parse("/p/https/cdn.example/a?_t=abc").unwrap();
        assert_eq!(target.url.query(), None);
    }

    #[test]
    fn parse_target_rejects_bad_paths() {
        assert_eq!(parse("/otra/ruta").unwrap_err(), "not_found");
        assert_eq!(parse("/p/ftp/host/x").unwrap_err(), "unsupported_scheme");
        assert_eq!(parse("/p/https").unwrap_err(), "bad_path");
        assert_eq!(parse("/p/https/user@host/x").unwrap_err(), "bad_path");
        assert_eq!(parse("/p/https/host:notaport/x").unwrap_err(), "bad_path");
    }

    #[test]
    fn blocked_ips_cover_private_ranges() {
        for ip in [
            "127.0.0.1",
            "10.1.2.3",
            "172.16.0.1",
            "192.168.1.1",
            "169.254.1.1",
            "0.0.0.0",
            "100.64.0.1",
            "224.0.0.1",
            "::1",
            "fe80::1",
            "fc00::1",
            "::ffff:127.0.0.1",
        ] {
            assert!(is_blocked_ip(ip.parse().unwrap()), "{ip} debería estar bloqueada");
        }
        for ip in ["8.8.8.8", "1.1.1.1", "2606:4700:4700::1111"] {
            assert!(!is_blocked_ip(ip.parse().unwrap()), "{ip} no debería estar bloqueada");
        }
    }

    #[test]
    fn token_check_uses_query_or_header() {
        let state = ProxyState::new();
        let uri: Uri = format!("/p/https/host/x?_t={}", state.token()).parse().unwrap();
        assert!(token_valid(&state, &uri, &HeaderMap::new()));
        let uri: Uri = "/p/https/host/x?_t=incorrecto".parse().unwrap();
        assert!(!token_valid(&state, &uri, &HeaderMap::new()));
        let mut headers = HeaderMap::new();
        headers.insert("x-auris-token", HeaderValue::from_str(state.token()).unwrap());
        assert!(token_valid(&state, &uri, &headers));
    }

    // ---------- Utilidades de integración ----------

    #[derive(Default)]
    struct UpstreamState {
        other_base: Mutex<Option<String>>,
        slow_dropped: Arc<AtomicBool>,
    }

    struct Env {
        state: Arc<ProxyState>,
        proxy_port: u16,
        up_base: String,
        up_state: Arc<UpstreamState>,
        tasks: Vec<JoinHandle<()>>,
    }

    impl Drop for Env {
        fn drop(&mut self) {
            for task in &self.tasks {
                task.abort();
            }
            self.state.abort_server();
        }
    }

    impl Env {
        fn proxied(&self, base: &str, path: &str, with_token: bool) -> String {
            let rest = base.strip_prefix("http://").expect("base http");
            let sep = if path.contains('?') { '&' } else { '?' };
            let mut url = format!(
                "http://127.0.0.1:{}/p/http/{}{}",
                self.proxy_port, rest, path
            );
            if with_token {
                url.push_str(&format!("{sep}_t={}", self.state.token()));
            }
            url
        }

        fn url(&self, path: &str) -> String {
            self.proxied(&self.up_base, path, true)
        }

        fn url_no_token(&self, path: &str) -> String {
            self.proxied(&self.up_base, path, false)
        }
    }

    struct DropFlag(Arc<AtomicBool>);
    impl Drop for DropFlag {
        fn drop(&mut self) {
            self.0.store(true, Ordering::SeqCst);
        }
    }

    async fn echo(State(_st): State<Arc<UpstreamState>>, req: Request) -> Response {
        let (parts, body) = req.into_parts();
        let bytes = axum::body::to_bytes(body, usize::MAX).await.unwrap_or_default();
        let mut headers = serde_json::Map::new();
        for (name, value) in parts.headers.iter() {
            if let Ok(text) = value.to_str() {
                headers.insert(
                    name.as_str().to_string(),
                    serde_json::Value::String(text.to_string()),
                );
            }
        }
        let json = serde_json::json!({
            "method": parts.method.as_str(),
            "path": parts.uri.path(),
            "query": parts.uri.query().unwrap_or(""),
            "headers": headers,
            "body_len": bytes.len(),
        });
        Response::builder()
            .status(200)
            .header("content-type", "application/json")
            .body(Body::from(json.to_string()))
            .unwrap()
    }

    async fn events() -> Response {
        let body = stream::unfold(0u32, |n| async move {
            if n >= 3 {
                return None;
            }
            tokio::time::sleep(Duration::from_millis(120)).await;
            Some((
                Ok::<Bytes, io::Error>(Bytes::from(format!("data: {n}\n\n"))),
                n + 1,
            ))
        });
        Response::builder()
            .status(200)
            .header("content-type", "text/event-stream")
            .header("cache-control", "public, max-age=60")
            .body(Body::from_stream(body))
            .unwrap()
    }

    async fn range_handler(req: Request) -> Response {
        let range = req
            .headers()
            .get("range")
            .and_then(|v| v.to_str().ok())
            .and_then(|r| r.strip_prefix("bytes="))
            .and_then(|r| r.split_once('-'))
            .and_then(|(a, b)| Some((a.parse::<usize>().ok()?, b.parse::<usize>().ok()?)));
        match range {
            Some((start, end)) if end >= start && end < 10 => {
                Response::builder()
                    .status(206)
                    .header("content-type", "video/mp4")
                    .header("content-range", format!("bytes {start}-{end}/10"))
                    .header("accept-ranges", "bytes")
                    .header("etag", "\"v1\"")
                    .body(Body::from(b"0123456789"[start..=end].to_vec()))
                    .unwrap()
            }
            _ => Response::builder()
                .status(200)
                .header("content-type", "video/mp4")
                .body(Body::from(&b"0123456789"[..]))
                .unwrap(),
        }
    }

    fn redirect_to(location: &str) -> Response {
        Response::builder()
            .status(302)
            .header("location", location)
            .body(Body::empty())
            .unwrap()
    }

    async fn redirect_same() -> Response {
        redirect_to("/api/ping")
    }

    async fn redirect_cross(State(st): State<Arc<UpstreamState>>) -> Response {
        let target = st
            .other_base
            .lock()
            .unwrap()
            .clone()
            .unwrap_or_else(|| "/api/ping".to_string());
        redirect_to(&format!("{target}/api/ping"))
    }

    async fn hop(AxumPath(n): AxumPath<u32>) -> Response {
        if n == 0 {
            redirect_to("/api/ping")
        } else {
            redirect_to(&format!("/hop/{}", n - 1))
        }
    }

    async fn slow(State(st): State<Arc<UpstreamState>>) -> Response {
        let guard = DropFlag(st.slow_dropped.clone());
        let body = stream::unfold((0u32, guard), |(n, guard)| async move {
            tokio::time::sleep(Duration::from_millis(40)).await;
            Some((
                Ok::<Bytes, io::Error>(Bytes::from(format!("data: {n}\n\n"))),
                (n + 1, guard),
            ))
        });
        Response::builder()
            .status(200)
            .header("content-type", "text/event-stream")
            .body(Body::from_stream(body))
            .unwrap()
    }

    async fn spawn_upstream() -> (String, Arc<UpstreamState>, JoinHandle<()>) {
        let state = Arc::new(UpstreamState::default());
        let app = Router::new()
            .route("/api/ping", any(echo))
            .route("/events", any(events))
            .route("/range", any(range_handler))
            .route("/redirect", any(redirect_same))
            .route("/redirect-cross", any(redirect_cross))
            .route("/hop/{n}", any(hop))
            .route("/slow", any(slow))
            .with_state(state.clone());
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let task = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        (format!("http://127.0.0.1:{port}"), state, task)
    }

    async fn env() -> Env {
        let (up_base, up_state, up_task) = spawn_upstream().await;
        let state = Arc::new(ProxyState::for_tests());
        let (proxy_port, proxy_task) = start(state.clone()).await.unwrap();
        state
            .register_media_host(&format!("{up_base}/"), HashMap::new())
            .unwrap();
        Env {
            state,
            proxy_port,
            up_base,
            up_state,
            tasks: vec![up_task, proxy_task],
        }
    }

    fn client() -> Client {
        Client::builder()
            .redirect(Policy::none())
            .no_proxy()
            .build()
            .unwrap()
    }

    fn app_origin() -> (&'static str, &'static str) {
        ("origin", APP_ORIGIN)
    }

    async fn json_body(resp: reqwest::Response) -> serde_json::Value {
        serde_json::from_str(&resp.text().await.unwrap()).unwrap()
    }

    // ---------- Pruebas de integración ----------

    #[tokio::test]
    async fn missing_or_invalid_token_is_forbidden() {
        let env = env().await;
        let http = client();

        let resp = http.get(env.url_no_token("/api/ping")).send().await.unwrap();
        assert_eq!(resp.status(), 403);

        let bad = format!(
            "http://127.0.0.1:{}/p/http/{}/api/ping?_t=incorrecto",
            env.proxy_port,
            env.up_base.strip_prefix("http://").unwrap()
        );
        let resp = http.get(bad).send().await.unwrap();
        assert_eq!(resp.status(), 403);

        let resp = http
            .request(Method::OPTIONS, env.url_no_token("/api/ping"))
            .header("origin", APP_ORIGIN)
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 403);

        let resp = http
            .get(env.url_no_token("/api/ping"))
            .header("x-auris-token", env.state.token())
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
    }

    #[tokio::test]
    async fn preflight_and_origin_restriction() {
        let env = env().await;
        let http = client();

        let resp = http
            .request(Method::OPTIONS, env.url("/api/ping"))
            .header("origin", APP_ORIGIN)
            .header("access-control-request-method", "POST")
            .header("access-control-request-headers", "x-foo, content-type")
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 204);
        assert_eq!(
            resp.headers().get("access-control-allow-origin").unwrap(),
            APP_ORIGIN
        );
        assert_eq!(
            resp.headers().get("access-control-allow-headers").unwrap(),
            "x-foo, content-type"
        );
        let methods = resp
            .headers()
            .get("access-control-allow-methods")
            .unwrap()
            .to_str()
            .unwrap();
        for method in ["GET", "HEAD", "POST", "PUT", "DELETE", "OPTIONS"] {
            assert!(methods.contains(method), "falta {method}");
        }
        assert!(resp
            .headers()
            .get("vary")
            .unwrap()
            .to_str()
            .unwrap()
            .contains("Origin"));

        // Origen distinto: sin Access-Control-Allow-Origin, pero con Vary.
        let resp = http
            .request(Method::OPTIONS, env.url("/api/ping"))
            .header("origin", "https://evil.example")
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 204);
        assert!(resp.headers().get("access-control-allow-origin").is_none());
        assert!(resp.headers().get("vary").is_some());

        let resp = http
            .get(env.url("/api/ping"))
            .header("origin", "https://evil.example")
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
        assert!(resp.headers().get("access-control-allow-origin").is_none());

        let resp = http
            .get(env.url("/api/ping"))
            .header("origin", APP_ORIGIN)
            .header("origin", "https://evil.example")
            .send()
            .await
            .unwrap();
        assert!(resp.headers().get("access-control-allow-origin").is_none());

        // Origen de la app: ACAO exacto, nunca `*`.
        let resp = http
            .get(env.url("/api/ping"))
            .header(app_origin().0, app_origin().1)
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
        assert_eq!(
            resp.headers().get("access-control-allow-origin").unwrap(),
            APP_ORIGIN
        );
        assert!(resp
            .headers()
            .get("access-control-expose-headers")
            .unwrap()
            .to_str()
            .unwrap()
            .contains("content-range"));
    }

    #[tokio::test]
    async fn host_outside_allowlist_is_forbidden() {
        let env = env().await;
        let http = client();
        let url = format!(
            "http://127.0.0.1:{}/p/https/evil.example/x?_t={}",
            env.proxy_port,
            env.state.token()
        );
        let resp = http.get(url).send().await.unwrap();
        assert_eq!(resp.status(), 403);
        assert_eq!(json_body(resp).await["error"], "host_not_allowed");

        // El backend fijo sí está en la allowlist (sin salir a la red: solo ruta inválida).
        let url = format!(
            "http://127.0.0.1:{}/p/https/anime.auristv.dpdns.org/x?_t={}",
            env.proxy_port,
            env.state.token()
        );
        assert!(env.state.is_host_allowed("https", "anime.auristv.dpdns.org", 443));
        let _ = url;
    }

    #[tokio::test]
    async fn private_literal_ip_is_blocked_without_test_flag() {
        let env = env().await;
        let strict = Arc::new(ProxyState::new());
        strict
            .register_media_host(&format!("{}/", env.up_base), HashMap::new())
            .unwrap();
        let (port, task) = start(strict.clone()).await.unwrap();
        let url = format!(
            "http://127.0.0.1:{}/p/http/{}/api/ping?_t={}",
            port,
            env.up_base.strip_prefix("http://").unwrap(),
            strict.token()
        );
        let resp = client().get(url).send().await.unwrap();
        assert_eq!(resp.status(), 403);
        assert_eq!(json_body(resp).await["error"], "blocked_host");
        task.abort();
        strict.abort_server();
    }

    #[tokio::test]
    async fn forwards_request_and_filters_headers() {
        let env = env().await;
        env.state
            .register_media_host(
                &env.up_base,
                HashMap::from([
                    ("Referer".to_string(), "https://cdn.example/ref".to_string()),
                    ("Origin".to_string(), "https://cdn.example".to_string()),
                    ("User-Agent".to_string(), "CustomUA/1.0".to_string()),
                ]),
            )
            .unwrap();
        let resp = client()
            .post(env.url("/api/ping?k=1&x=2"))
            .header("origin", APP_ORIGIN)
            .header("referer", "https://tauri.localhost/inicio")
            .header("cookie", "session=abc")
            .header("accept-encoding", "gzip, br")
            .header("x-custom", "hola")
            .body("payload")
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
        assert_eq!(
            resp.headers().get("access-control-allow-origin").unwrap(),
            APP_ORIGIN
        );
        let body = json_body(resp).await;
        assert_eq!(body["method"], "POST");
        assert_eq!(body["path"], "/api/ping");
        assert_eq!(body["query"], "k=1&x=2");
        assert_eq!(body["body_len"], 7);
        let headers = &body["headers"];
        assert_eq!(headers["referer"], "https://cdn.example/ref");
        assert_eq!(headers["origin"], "https://cdn.example");
        assert_eq!(headers["user-agent"], "CustomUA/1.0");
        assert_eq!(headers["accept-encoding"], "identity");
        assert_eq!(headers["x-custom"], "hola");
        assert!(headers.get("cookie").is_none());
        assert!(headers.get("x-auris-token").is_none());
        assert!(!body.to_string().contains(env.state.token()));
    }

    #[tokio::test]
    async fn default_user_agent_when_host_has_no_headers() {
        let env = env().await;
        let resp = client()
            .get(env.url("/api/ping"))
            .header("user-agent", "WebView2-Local")
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
        let body = json_body(resp).await;
        assert_eq!(body["headers"]["user-agent"], DEFAULT_USER_AGENT);
        assert!(body["headers"].get("referer").is_none());
    }

    #[tokio::test]
    async fn range_and_if_range_are_forwarded_and_206_passes_through() {
        let env = env().await;
        let http = client();

        let resp = http
            .get(env.url("/api/ping"))
            .header("range", "bytes=2-5")
            .header("if-range", "\"v1\"")
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
        let body = json_body(resp).await;
        assert_eq!(body["headers"]["range"], "bytes=2-5");
        assert_eq!(body["headers"]["if-range"], "\"v1\"");

        let resp = http
            .get(env.url("/range"))
            .header("range", "bytes=2-5")
            .header("origin", APP_ORIGIN)
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 206);
        assert_eq!(resp.headers().get("content-range").unwrap(), "bytes 2-5/10");
        assert_eq!(resp.headers().get("accept-ranges").unwrap(), "bytes");
        assert_eq!(resp.headers().get("etag").unwrap(), "\"v1\"");
        assert_eq!(resp.headers().get("content-type").unwrap(), "video/mp4");
        assert_eq!(resp.text().await.unwrap(), "2345");
    }

    #[tokio::test]
    async fn sse_streams_without_buffering() {
        let env = env().await;
        let mut resp = client()
            .get(env.url("/events"))
            .header("accept", "text/event-stream")
            .header("origin", APP_ORIGIN)
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
        let headers = resp.headers().clone();
        assert_eq!(headers.get("content-type").unwrap(), "text/event-stream");
        assert_eq!(headers.get("cache-control").unwrap(), "no-cache");
        assert_eq!(headers.get("x-accel-buffering").unwrap(), "no");
        assert!(headers.get("content-length").is_none());

        let first = tokio::time::timeout(Duration::from_secs(3), resp.chunk())
            .await
            .expect("timeout esperando el primer evento")
            .unwrap()
            .unwrap();
        let first_text = String::from_utf8_lossy(&first).to_string();
        assert!(first_text.contains("data: 0"), "primer chunk: {first_text:?}");
        assert!(
            !first_text.contains("data: 2"),
            "el proxy acumuló el stream: {first_text:?}"
        );

        let mut all = first_text;
        while let Some(chunk) = tokio::time::timeout(Duration::from_secs(3), resp.chunk())
            .await
            .expect("timeout esperando el resto del stream")
            .unwrap()
        {
            all.push_str(&String::from_utf8_lossy(&chunk));
        }
        assert!(all.contains("data: 1"));
        assert!(all.contains("data: 2"));
    }

    #[tokio::test]
    async fn redirects_are_followed_and_injected_headers_switch_by_host() {
        let env = env().await;
        let (other_base, _other_state, other_task) = spawn_upstream().await;
        *env.up_state.other_base.lock().unwrap() = Some(other_base.clone());

        // Mismo host: se conservan las cabeceras inyectadas.
        env.state
            .register_media_host(
                &env.up_base,
                HashMap::from([("referer".to_string(), "https://a.example/ref".to_string())]),
            )
            .unwrap();
        // Host de destino: registrado con sus propias cabeceras.
        env.state
            .register_media_host(
                &other_base,
                HashMap::from([("referer".to_string(), "https://b.example/ref".to_string())]),
            )
            .unwrap();
        let http = client();

        let resp = http
            .get(env.url("/redirect"))
            .header("referer", "https://tauri.localhost/origen")
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
        let body = json_body(resp).await;
        assert_eq!(body["path"], "/api/ping");
        assert_eq!(body["headers"]["referer"], "https://a.example/ref");

        // Cambio de host: se descartan las cabeceras del host anterior y se aplican las del nuevo.
        let resp = http.get(env.url("/redirect-cross")).send().await.unwrap();
        assert_eq!(resp.status(), 200);
        let body = json_body(resp).await;
        assert_eq!(body["path"], "/api/ping");
        assert_eq!(body["headers"]["referer"], "https://b.example/ref");
        assert_eq!(body["headers"]["user-agent"], DEFAULT_USER_AGENT);
        assert!(body["headers"].get("origin").is_none());

        // Cambio de host a uno sin cabeceras registradas: sin Referer y con UA por defecto.
        env.state
            .register_media_host(&other_base, HashMap::new())
            .unwrap();
        let resp = http.get(env.url("/redirect-cross")).send().await.unwrap();
        assert_eq!(resp.status(), 200);
        let body = json_body(resp).await;
        assert!(body["headers"].get("referer").is_none());
        assert_eq!(body["headers"]["user-agent"], DEFAULT_USER_AGENT);

        other_task.abort();
    }

    #[tokio::test]
    async fn redirect_limit_returns_502_json() {
        let env = env().await;
        let http = client();

        let resp = http.get(env.url("/hop/3")).send().await.unwrap();
        assert_eq!(resp.status(), 200);

        let resp = http
            .get(env.url("/hop/9"))
            .header("origin", APP_ORIGIN)
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 502);
        assert_eq!(
            resp.headers().get("access-control-allow-origin").unwrap(),
            APP_ORIGIN
        );
        assert_eq!(json_body(resp).await["error"], "too_many_redirects");
    }

    #[tokio::test]
    async fn dropping_client_response_closes_upstream() {
        let env = env().await;
        let mut resp = client()
            .get(env.url("/slow"))
            .header("accept", "text/event-stream")
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
        let first = tokio::time::timeout(Duration::from_secs(3), resp.chunk())
            .await
            .expect("timeout esperando el primer chunk")
            .unwrap()
            .unwrap();
        assert!(String::from_utf8_lossy(&first).contains("data: 0"));
        drop(resp);

        let deadline = Instant::now() + Duration::from_secs(3);
        while !env.up_state.slow_dropped.load(Ordering::SeqCst) {
            if Instant::now() >= deadline {
                panic!("el upstream no se cerró al soltar el cliente");
            }
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
    }

    fn pct(value: &str) -> String {
        value
            .bytes()
            .map(|b| {
                if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
                    (b as char).to_string()
                } else {
                    format!("%{b:02X}")
                }
            })
            .collect()
    }

    #[tokio::test]
    async fn allorigins_requires_token_and_wraps_contents() {
        let env = env().await;
        let http = client();
        let target = format!("{}/api/ping?x=1", env.up_base);
        let base = format!("http://127.0.0.1:{}/allorigins?url={}", env.proxy_port, pct(&target));

        let resp = http.get(&base).send().await.unwrap();
        assert_eq!(resp.status(), 403);

        let url = format!("{base}&_t={}", env.state.token());
        let resp = http
            .get(&url)
            .header("origin", APP_ORIGIN)
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
        assert_eq!(
            resp.headers().get("access-control-allow-origin").unwrap(),
            APP_ORIGIN
        );
        let body = json_body(resp).await;
        let contents: serde_json::Value =
            serde_json::from_str(body["contents"].as_str().expect("contents string")).unwrap();
        assert_eq!(contents["path"], "/api/ping");
        assert_eq!(contents["query"], "x=1");
    }

    #[tokio::test]
    async fn allorigins_rejects_hosts_outside_oauth_allowlist() {
        let strict = Arc::new(ProxyState::new());
        let (port, task) = start(strict.clone()).await.unwrap();
        let target = "https://evil.example/oauth/token";
        let url = format!(
            "http://127.0.0.1:{port}/allorigins?url={}&_t={}",
            pct(target),
            strict.token()
        );
        let resp = client().get(url).send().await.unwrap();
        assert_eq!(resp.status(), 403);
        assert_eq!(json_body(resp).await["error"], "host_not_allowed");
        task.abort();
        strict.abort_server();
    }

    #[tokio::test]
    async fn request_body_over_limit_is_rejected() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let env = env().await;
        let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", env.proxy_port))
            .await
            .unwrap();
        let request = format!(
            "POST /p/http/{}/api/ping?_t={} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            env.up_base.strip_prefix("http://").unwrap(),
            env.state.token(),
            MAX_BODY_BYTES + 1
        );
        stream.write_all(request.as_bytes()).await.unwrap();
        let mut buf = Vec::new();
        tokio::time::timeout(Duration::from_secs(3), stream.read_to_end(&mut buf))
            .await
            .expect("timeout esperando la respuesta 413")
            .unwrap();
        let text = String::from_utf8_lossy(&buf);
        assert!(text.starts_with("HTTP/1.1 413"), "respuesta: {text}");
        assert!(text.contains("body_too_large"));
    }
}
