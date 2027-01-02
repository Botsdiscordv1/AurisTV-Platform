//! Resolvedor de embeds en segundo plano mediante WebView oculta (Tauri v2).
//!
//! Cuando el servidor devuelve un embed (ej. por bloqueo 403 de IP datacenter),
//! este módulo abre una `WebviewWindow` invisible con la IP residencial del usuario,
//! intercepta `fetch`, `XHR` y `<video>.src` hasta capturar el `.m3u8`/`.mpd` real,
//! registra el host en `ProxyState` con su `Referer`/`User-Agent` y cierra la ventana.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde::Serialize;
use tauri::{AppHandle, State, WebviewUrl, WebviewWindowBuilder};
use tokio::sync::oneshot;

use crate::state::ProxyState;

const DEFAULT_TIMEOUT_MS: u64 = 15_000;

#[derive(Debug, Clone)]
pub struct CapturedStream {
    pub stream_url: String,
    pub referer: String,
    pub user_agent: String,
}

#[derive(Default)]
pub struct EmbedResolverState {
    pending: Mutex<HashMap<String, oneshot::Sender<CapturedStream>>>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedEmbed {
    pub stream_url: String,
    pub proxied_url: String,
    pub headers: HashMap<String, String>,
}

fn build_sniffer_script(label: &str) -> String {
    format!(
        r#"(function() {{
  if (window.__aurisSnifferInstalled) return;
  window.__aurisSnifferInstalled = true;
  const LABEL = {label_json};
  let reported = false;

  // Bloquear popups/anuncios
  try {{ window.open = function() {{ return null; }}; }} catch (_) {{}}

  function looksLikeStream(url) {{
    if (!url || typeof url !== 'string') return false;
    const lower = url.toLowerCase();
    if (lower.startsWith('blob:') || lower.startsWith('data:')) return false;
    return lower.includes('.m3u8') ||
      lower.includes('.mpd') ||
      lower.includes('.mp4') ||
      lower.includes('master.txt') ||
      lower.includes('/playlist');
  }}

  function report(url) {{
    if (reported || !looksLikeStream(url)) return;
    reported = true;
    try {{
      const payload = JSON.stringify({{
        streamUrl: url,
        referer: window.location.href || '',
        userAgent: navigator.userAgent || ''
      }});
      window.location.href = 'https://auris-resolved.local/?data=' + encodeURIComponent(payload);
    }} catch (_) {{}}
  }}

  // 1. Hook fetch
  const origFetch = window.fetch;
  if (typeof origFetch === 'function') {{
    window.fetch = function(input, init) {{
      try {{
        const u = typeof input === 'string' ? input : (input && input.url);
        report(u);
      }} catch (_) {{}}
      return origFetch.apply(this, arguments);
    }};
  }}

  // 2. Hook XMLHttpRequest
  const origOpen = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function(method, url) {{
    try {{ report(url); }} catch (_) {{}}
    return origOpen.apply(this, arguments);
  }};

  // 3. Hook HTMLMediaElement.src
  const srcDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
  if (srcDesc && srcDesc.set) {{
    Object.defineProperty(HTMLMediaElement.prototype, 'src', {{
      configurable: true,
      enumerable: srcDesc.enumerable,
      get: srcDesc.get,
      set: function(val) {{
        try {{ report(val); }} catch (_) {{}}
        return srcDesc.set.call(this, val);
      }}
    }});
  }}
  // 4. Auto-click en botones de Play o centro si el embed espera interacción
  let clicks = 0;
  const clickTimer = setInterval(function() {{
    if (reported || clicks > 8) {{
      clearInterval(clickTimer);
      return;
    }}
    clicks++;
    try {{
      const btn = document.querySelector('button, .play, [class*="play"], [id*="play"], video');
      if (btn && typeof btn.click === 'function') btn.click();
    }} catch (_) {{}}
  }}, 1000);
}})();"#,
        label_json = serde_json::to_string(label).unwrap_or_else(|_| "\"\"".to_string())
    )
}

#[tauri::command]
pub fn report_resolved_embed(
    resolver_state: State<'_, Arc<EmbedResolverState>>,
    label: String,
    stream_url: String,
    referer: String,
    user_agent: String,
) {
    if let Ok(mut map) = resolver_state.pending.lock() {
        if let Some(tx) = map.remove(&label) {
            let _ = tx.send(CapturedStream {
                stream_url,
                referer,
                user_agent,
            });
        }
    }
}

#[tauri::command]
pub async fn resolve_embed(
    app: AppHandle,
    resolver_state: State<'_, Arc<EmbedResolverState>>,
    proxy_state: State<'_, Arc<ProxyState>>,
    url: String,
    timeout_ms: Option<u64>,
) -> Result<ResolvedEmbed, String> {
    let parsed = reqwest::Url::parse(&url).map_err(|e| format!("URL inválida: {e}"))?;
    if parsed.scheme() != "http" && parsed.scheme() != "https" {
        return Err("Solo se soportan URLs http/https".to_string());
    }

    let label = format!("embed_resolver_{}", rand::random::<u32>());
    let (tx, rx) = oneshot::channel::<CapturedStream>();

    {
        let mut map = resolver_state
            .pending
            .lock()
            .map_err(|_| "lock poisoned".to_string())?;
        map.insert(label.clone(), tx);
    }

    let script = build_sniffer_script(&label);
    let (win_tx, win_rx) = oneshot::channel::<Result<tauri::WebviewWindow, String>>();
    let app_clone = app.clone();
    let label_clone = label.clone();
    let state_clone = resolver_state.inner().clone();
    app.run_on_main_thread(move || {
        let data_dir = std::env::temp_dir().join("auristv_embed_resolver");
        let label_for_nav = label_clone.clone();
        let built = WebviewWindowBuilder::new(&app_clone, &label_clone, WebviewUrl::External(parsed))
            .title("AurisTV Resolver")
            .data_directory(data_dir)
            .visible(false)
            .skip_taskbar(true)
            .inner_size(1280.0, 720.0)
            .initialization_script(&script)
            .on_navigation(move |nav_url| {
                if nav_url.host_str() == Some("auris-resolved.local") {
                    if let Some((_, encoded)) = nav_url.query_pairs().find(|(k, _)| k == "data") {
                        if let Ok(json_val) = serde_json::from_str::<serde_json::Value>(&encoded) {
                            let stream_url = json_val["streamUrl"].as_str().unwrap_or("").to_string();
                            let referer = json_val["referer"].as_str().unwrap_or("").to_string();
                            let user_agent = json_val["userAgent"].as_str().unwrap_or("").to_string();
                            if !stream_url.is_empty() {
                                if let Ok(mut map) = state_clone.pending.lock() {
                                    if let Some(tx) = map.remove(&label_for_nav) {
                                        let _ = tx.send(CapturedStream {
                                            stream_url,
                                            referer,
                                            user_agent,
                                        });
                                    }
                                }
                            }
                        }
                    }
                    return false;
                }
                true
            })
            .build()
            .map_err(|e| format!("No se pudo crear WebView oculta: {e}"));
        let _ = win_tx.send(built);
    })
    .map_err(|e| {
        if let Ok(mut map) = resolver_state.pending.lock() {
            map.remove(&label);
        }
        format!("No se pudo programar creación en hilo principal: {e}")
    })?;

    let win = match win_rx.await {
        Ok(Ok(w)) => w,
        Ok(Err(e)) => {
            if let Ok(mut map) = resolver_state.pending.lock() {
                map.remove(&label);
            }
            return Err(e);
        }
        Err(_) => {
            if let Ok(mut map) = resolver_state.pending.lock() {
                map.remove(&label);
            }
            return Err("Canal de creación de WebView cerrado".to_string());
        }
    };

    let wait_ms = timeout_ms.unwrap_or(DEFAULT_TIMEOUT_MS).clamp(3_000, 30_000);
    let res = tokio::time::timeout(Duration::from_millis(wait_ms), rx).await;

    // Cerrar la ventana oculta siempre al terminar
    let _ = win.close();
    if let Ok(mut map) = resolver_state.pending.lock() {
        map.remove(&label);
    }

    let captured = match res {
        Ok(Ok(c)) => c,
        Ok(Err(_)) => return Err("Canal de resolución cerrado".to_string()),
        Err(_) => return Err("Timeout esperando stream del embed".to_string()),
    };

    let mut headers = HashMap::new();
    if !captured.referer.is_empty() {
        if let Ok(ref_url) = reqwest::Url::parse(&captured.referer) {
            if let Some(host) = ref_url.host_str() {
                let origin = format!("{}://{}", ref_url.scheme(), host);
                headers.insert("Origin".to_string(), origin);
            }
        }
        headers.insert("Referer".to_string(), captured.referer);
    }
    if !captured.user_agent.is_empty() {
        headers.insert("User-Agent".to_string(), captured.user_agent);
    }

    let proxied_url = proxy_state.register_media_host(&captured.stream_url, headers.clone())?;

    Ok(ResolvedEmbed {
        stream_url: captured.stream_url,
        proxied_url,
        headers,
    })
}
