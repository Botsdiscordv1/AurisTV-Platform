//! Estado compartido del escritorio: token del proxy, puerto, allowlist de hosts
//! y estado de reproducción. Ver `docs/PLAN_TAURI_DESKTOP.md` (secciones 6 y 7).

use std::collections::HashMap;
use std::fmt::Write as _;
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::{Mutex, RwLock};

use reqwest::Url;

/// Origen exacto de la app Tauri (con `use_https_scheme(true)`).
pub const APP_ORIGIN: &str = "https://tauri.localhost";

/// Hosts del backend siempre permitidos (puerto por defecto, http/https).
pub const FIXED_HOSTS: [&str; 3] = [
    "anime.auristv.dpdns.org",
    "movies-series.auristv.dpdns.org",
    "kdramas.auristv.dpdns.org",
];

/// User-Agent de escritorio (tipo Edge/Chrome) por defecto en el proxy.
pub const DEFAULT_USER_AGENT: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0";

/// Excepción de desarrollo para el servidor local de deportes (desactivada por defecto).
pub const DEV_SPORTS_HOST: &str = "localhost";
pub const DEV_SPORTS_PORT: u16 = 3003;

/// Título de ventana truncado a ~60 caracteres.
const MAX_TITLE_CHARS: usize = 60;

#[derive(Clone, Debug, Default)]
pub struct PlaybackState {
    pub is_playing: bool,
    pub title: String,
    pub subtitle: Option<String>,
    pub cover_url: Option<String>,
}

pub struct ProxyState {
    token: String,
    port: AtomicU16,
    /// Allowlist dinámica: clave `esquema://host[:puerto]` -> cabeceras por host.
    media_hosts: RwLock<HashMap<String, HashMap<String, String>>>,
    /// Solo para pruebas: permite loopback/IP privadas en el upstream.
    allow_loopback: bool,
    /// Excepción de desarrollo `http://localhost:3003` (desactivada por defecto).
    dev_sports_enabled: bool,
    playback: RwLock<PlaybackState>,
    server_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl ProxyState {
    pub fn new() -> Self {
        Self::with_policy(false, false)
    }

    #[cfg(test)]
    pub fn for_tests() -> Self {
        Self::with_policy(true, false)
    }

    #[cfg(test)]
    pub fn for_tests_with_dev_sports() -> Self {
        Self::with_policy(false, true)
    }

    fn with_policy(allow_loopback: bool, dev_sports_enabled: bool) -> Self {
        Self {
            token: generate_token(),
            port: AtomicU16::new(0),
            media_hosts: RwLock::new(HashMap::new()),
            allow_loopback,
            dev_sports_enabled,
            playback: RwLock::new(PlaybackState::default()),
            server_task: Mutex::new(None),
        }
    }

    pub fn token(&self) -> &str {
        &self.token
    }

    pub fn port(&self) -> u16 {
        self.port.load(Ordering::SeqCst)
    }

    pub fn set_port(&self, port: u16) {
        self.port.store(port, Ordering::SeqCst);
    }

    pub fn allow_loopback(&self) -> bool {
        self.allow_loopback
    }

    pub fn set_server_task(&self, task: tokio::task::JoinHandle<()>) {
        if let Ok(mut guard) = self.server_task.lock() {
            *guard = Some(task);
        }
    }

    pub fn abort_server(&self) {
        if let Ok(mut guard) = self.server_task.lock() {
            if let Some(task) = guard.take() {
                task.abort();
            }
        }
    }

    /// Registra un host de medios (solo http/https) con sus cabeceras por host.
    /// Devuelve la clave normalizada `esquema://host[:puerto]`.
    pub fn register_media_host(
        &self,
        url: &str,
        headers: HashMap<String, String>,
    ) -> Result<String, String> {
        let parsed = Url::parse(url).map_err(|_| "invalid_url".to_string())?;
        let scheme = parsed.scheme().to_ascii_lowercase();
        if scheme != "http" && scheme != "https" {
            return Err("unsupported_scheme".to_string());
        }
        if !parsed.username().is_empty() || parsed.password().is_some() {
            return Err("invalid_url".to_string());
        }
        let host = normalized_host(&parsed).ok_or_else(|| "invalid_url".to_string())?;
        let port = parsed
            .port_or_known_default()
            .ok_or_else(|| "invalid_url".to_string())?;
        let key = entry_key(&scheme, &host, port);

        let mut clean = HashMap::new();
        for (name, value) in headers {
            let lower = name.to_ascii_lowercase();
            if lower.is_empty()
                || !is_injectable_header(&lower)
                || value.contains('\r')
                || value.contains('\n')
            {
                continue;
            }
            clean.insert(lower, value);
        }
        if let Ok(mut guard) = self.media_hosts.write() {
            guard.insert(key.clone(), clean);
        }
        Ok(key)
    }

    /// Comprueba si `esquema://host[:puerto]` está en la allowlist fija o dinámica.
    pub fn is_host_allowed(&self, scheme: &str, host: &str, port: u16) -> bool {
        let scheme = scheme.to_ascii_lowercase();
        let host = host.to_ascii_lowercase();
        let default_port = if scheme == "https" { 443 } else { 80 };
        if port == default_port && FIXED_HOSTS.contains(&host.as_str()) {
            return true;
        }
        if self.dev_sports_enabled
            && scheme == "http"
            && host == DEV_SPORTS_HOST
            && port == DEV_SPORTS_PORT
        {
            return true;
        }
        let key = entry_key(&scheme, &host, port);
        self.media_hosts
            .read()
            .map(|guard| guard.contains_key(&key))
            .unwrap_or(false)
    }

    /// Cabeceras registradas para el host (si existe en la allowlist dinámica).
    pub fn headers_for(
        &self,
        scheme: &str,
        host: &str,
        port: u16,
    ) -> Option<HashMap<String, String>> {
        let key = entry_key(&scheme.to_ascii_lowercase(), &host.to_ascii_lowercase(), port);
        self.media_hosts
            .read()
            .ok()
            .and_then(|guard| guard.get(&key).cloned())
    }

    pub fn set_playback_state(&self, is_playing: bool, title: String) {
        let title: String = title.trim().chars().take(MAX_TITLE_CHARS).collect();
        if let Ok(mut guard) = self.playback.write() {
            guard.is_playing = is_playing;
            guard.title = title;
        }
    }

    /// Establece el subtítulo (info de episodio) para el SMTC.
    pub fn set_subtitle(&self, subtitle: Option<String>) {
        if let Ok(mut guard) = self.playback.write() {
            guard.subtitle = subtitle;
        }
    }

    /// Establece la URL de la miniatura (cover art) para el SMTC.
    pub fn set_cover_url(&self, cover_url: Option<String>) {
        if let Ok(mut guard) = self.playback.write() {
            guard.cover_url = cover_url;
        }
    }

    /// Se lee en la Fase 4 (barra de tareas/bandeja) y en las pruebas.
    #[allow(dead_code)]
    pub fn playback_state(&self) -> PlaybackState {
        self.playback
            .read()
            .map(|guard| guard.clone())
            .unwrap_or_default()
    }
}

/// Clave normalizada `esquema://host[:puerto]` (el puerto por defecto se omite).
pub fn entry_key(scheme: &str, host: &str, port: u16) -> String {
    let default_port = if scheme == "https" { 443 } else { 80 };
    if port == default_port {
        format!("{scheme}://{host}")
    } else {
        format!("{scheme}://{host}:{port}")
    }
}

/// Host de una URL normalizado (minúsculas, sin corchetes en IPv6).
pub fn normalized_host(url: &Url) -> Option<String> {
    url.host_str().map(|host| {
        host.trim_start_matches('[')
            .trim_end_matches(']')
            .to_ascii_lowercase()
    })
}

/// Cabeceras que nunca se inyectan desde el registro de hosts ni desde el cliente.
pub fn is_injectable_header(name: &str) -> bool {
    !matches!(
        name,
        "host"
            | "content-length"
            | "connection"
            | "transfer-encoding"
            | "cookie"
            | "accept-encoding"
            | "x-auris-token"
            | "keep-alive"
            | "te"
            | "trailer"
            | "upgrade"
            | "proxy-connection"
            | "proxy-authenticate"
            | "proxy-authorization"
    )
}

/// Genera 32 bytes aleatorios en hexadecimal (64 caracteres) por ejecución.
fn generate_token() -> String {
    use rand::RngCore;
    let mut bytes = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    let mut out = String::with_capacity(64);
    for byte in bytes {
        let _ = write!(out, "{byte:02x}");
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn headers(pairs: &[(&str, &str)]) -> HashMap<String, String> {
        pairs
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect()
    }

    #[test]
    fn token_is_64_hex_chars_and_unique() {
        let a = ProxyState::new();
        let b = ProxyState::new();
        assert_eq!(a.token().len(), 64);
        assert!(a.token().chars().all(|c| c.is_ascii_hexdigit()));
        assert_ne!(a.token(), b.token());
    }

    #[test]
    fn fixed_hosts_allowed_only_on_default_port() {
        let state = ProxyState::new();
        assert!(state.is_host_allowed("https", "anime.auristv.dpdns.org", 443));
        assert!(state.is_host_allowed("http", "anime.auristv.dpdns.org", 80));
        assert!(state.is_host_allowed("https", "movies-series.auristv.dpdns.org", 443));
        assert!(state.is_host_allowed("https", "kdramas.auristv.dpdns.org", 443));
        assert!(!state.is_host_allowed("https", "anime.auristv.dpdns.org", 8443));
        assert!(!state.is_host_allowed("https", "evil.example", 443));
        assert!(!state.is_host_allowed("https", "ANIME.auristv.dpdns.org.evil.example", 443));
    }

    #[test]
    fn dynamic_host_registration_and_scheme_match() {
        let state = ProxyState::new();
        let key = state
            .register_media_host("https://cdn.example/a/master.m3u8?k=1", HashMap::new())
            .unwrap();
        assert_eq!(key, "https://cdn.example");
        assert!(state.is_host_allowed("https", "cdn.example", 443));
        assert!(!state.is_host_allowed("http", "cdn.example", 80));
        assert!(!state.is_host_allowed("https", "cdn.example", 8443));

        let key = state
            .register_media_host("http://cdn.example:8080/x", HashMap::new())
            .unwrap();
        assert_eq!(key, "http://cdn.example:8080");
        assert!(state.is_host_allowed("http", "cdn.example", 8080));
    }

    #[test]
    fn registration_rejects_invalid_schemes_and_sanitizes_headers() {
        let state = ProxyState::new();
        assert!(state.register_media_host("ftp://cdn.example/x", HashMap::new()).is_err());
        assert!(state.register_media_host("file:///C:/x", HashMap::new()).is_err());
        assert!(state.register_media_host("not a url", HashMap::new()).is_err());
        assert!(state.register_media_host("https://user:pass@cdn.example/x", HashMap::new()).is_err());

        state
            .register_media_host(
                "https://cdn.example/x",
                headers(&[
                    ("Referer", "https://cdn.example/"),
                    ("User-Agent", "UA/1.0"),
                    ("Cookie", "a=b"),
                    ("Host", "evil.example"),
                    ("X-Bad", "line\r\ninjected: 1"),
                ]),
            )
            .unwrap();
        let stored = state.headers_for("https", "cdn.example", 443).unwrap();
        assert_eq!(stored.get("referer").map(String::as_str), Some("https://cdn.example/"));
        assert_eq!(stored.get("user-agent").map(String::as_str), Some("UA/1.0"));
        assert!(!stored.contains_key("cookie"));
        assert!(!stored.contains_key("host"));
        assert!(!stored.contains_key("x-bad"));
    }

    #[test]
    fn dev_sports_exception_is_off_by_default() {
        let state = ProxyState::new();
        assert!(!state.is_host_allowed("http", "localhost", 3003));
        assert!(!state.is_host_allowed("https", "localhost", 443));

        let dev = ProxyState::for_tests_with_dev_sports();
        assert!(dev.is_host_allowed("http", "localhost", 3003));
        assert!(!dev.is_host_allowed("http", "localhost", 3004));
        assert!(!dev.is_host_allowed("https", "localhost", 3003));
    }

    #[test]
    fn playback_state_truncates_title() {
        let state = ProxyState::new();
        let long = "x".repeat(100);
        state.set_playback_state(true, long);
        let playback = state.playback_state();
        assert!(playback.is_playing);
        assert_eq!(playback.title.chars().count(), 60);
    }
}
