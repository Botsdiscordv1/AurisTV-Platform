//! Ventana de login social (AniList / Simkl) y captura del callback.
//! Ver `docs/PLAN_TAURI_DESKTOP.md` (sección 8, punto 7).

use tauri::{AppHandle, Emitter, Manager, Url, WebviewUrl, WebviewWindowBuilder};

const OAUTH_WINDOW: &str = "oauth";
const MAIN_WINDOW: &str = "main";
const CALLBACK_HOST: &str = "auristv.dpdns.org";
const CALLBACK_PATH: &str = "/auth.html";

/// Abre la ventana `oauth` con la URL de autorización. Al navegar a
/// `https://auristv.dpdns.org/auth.html...` emite `oauth-callback-url` a la
/// ventana principal y cierra la ventana.
pub fn open_oauth_popup(app: &AppHandle, url: &str) -> Result<(), String> {
    let parsed = Url::parse(url).map_err(|_| "invalid_url".to_string())?;
    if parsed.scheme() != "https" {
        return Err("unsupported_scheme".to_string());
    }
    if let Some(existing) = app.get_webview_window(OAUTH_WINDOW) {
        let _ = existing.close();
    }

    let handle = app.clone();
    WebviewWindowBuilder::new(app, OAUTH_WINDOW, WebviewUrl::External(parsed))
        .title("AurisTV — Iniciar sesión")
        .inner_size(600.0, 700.0)
        .center()
        .use_https_scheme(true)
        .on_navigation(move |nav_url| {
            if is_callback(nav_url) {
                let callback = nav_url.as_str().to_string();
                let handle = handle.clone();
                tauri::async_runtime::spawn(async move {
                    finish_oauth(&handle, &callback);
                });
                return false;
            }
            true
        })
        .build()
        .map_err(|e| e.to_string())?;
    Ok(())
}

fn is_callback(url: &Url) -> bool {
    url.host_str() == Some(CALLBACK_HOST) && url.path() == CALLBACK_PATH
}

fn finish_oauth(handle: &AppHandle, callback_url: &str) {
    let _ = handle.emit_to(MAIN_WINDOW, "oauth-callback-url", callback_url.to_string());
    if let Some(window) = handle.get_webview_window(OAUTH_WINDOW) {
        let _ = window.close();
    }
}
