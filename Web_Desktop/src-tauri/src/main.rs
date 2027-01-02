#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod commands;
mod embed_resolver;
mod keep_awake;
mod media_keys;
mod oauth;
mod proxy;
mod smtc;
mod state;
mod taskbar;
mod tray;
mod update;

use std::sync::Arc;

use tauri::{Manager, RunEvent, WebviewUrl, WebviewWindowBuilder};

use state::ProxyState;

pub(crate) const MAIN_WINDOW: &str = "main";

/// Argumentos de WebView2 para esta ventana.
///
/// WebView2 (Chromium) registra su propia sesión SMTC cuando un `<video>`
/// reproduce. Como el proceso `msedgewebview2.exe` no tiene AUMID ni acceso
/// directo en el Menú Inicio, Windows muestra "Aplicación desconocida" en el
/// volante de medios y roba los controles a la sesión de AurisTV.
///
/// `MediaKeysListenerManager::IsMediaKeysListenerManagerEnabled()` devuelve
/// `base::FeatureList::IsEnabled(media::kHardwareMediaKeyHandling)` y solo
/// entonces se crea el `SystemMediaControlsNotifier` de Windows: desactivar
/// esa feature impide que Chromium se registre en SMTC.
///
/// Al usar `WebviewWindowBuilder::additional_browser_args` se REEMPLAZAN los
/// argumentos por defecto de wry, así que hay que incluirlos de nuevo
/// (`msWebOOUI`, `msPdfOOUI`, `msSmartScreenProtection`) junto con el
/// `--autoplay-policy` que Tauri añade por defecto.
pub(crate) const WEBVIEW2_BROWSER_ARGS: &str = "--disable-features=msWebOOUI,msPdfOOUI,msSmartScreenProtection,HardwareMediaKeyHandling \
                                     --autoplay-policy=no-user-gesture-required";

fn main() {
    // AUMID + acceso directo en el Menú Inicio: debe fijarse ANTES de crear
    // la ventana para que Windows muestre "AurisTV" en el volante de medios.
    smtc::preload_aumid_and_shortcut();

    let app = tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            if let Some(window) = app.get_webview_window(MAIN_WINDOW) {
                let _ = window.unminimize();
                let _ = window.show();
                let _ = window.set_focus();
            }
        }))
        .setup(|app| {
            let state = Arc::new(ProxyState::new());
            let (port, task) = tauri::async_runtime::block_on(proxy::start(state.clone()))
                .map_err(|e| format!("no se pudo iniciar el proxy local: {e}"))?;
            state.set_port(port);
            state.set_server_task(task);
            app.manage(state.clone());

            let token = serde_json::to_string(state.token()).unwrap_or_else(|_| "\"\"".to_string());
            let desktop_js = include_str!("../web/auris_desktop.js");
            let script = format!(
                "window.__AURIS_DESKTOP__ = {{ 
  port: {port}, 
  token: {token}, 
  origin: location.origin,
  minimize() {{
    window.__TAURI_INTERNALS__.invoke('plugin:window|minimize');
  }},
  toggleMaximize() {{
    window.__TAURI_INTERNALS__.invoke('plugin:window|internal_toggle_maximize');
  }},
  close() {{
    window.__TAURI_INTERNALS__.invoke('plugin:window|close');
  }}
}};
{desktop_js}"
            );
            let window = WebviewWindowBuilder::new(app, MAIN_WINDOW, WebviewUrl::App("index.html".into()))
                .title("AurisTV")
                .inner_size(1280.0, 720.0)
                .min_inner_size(960.0, 540.0)
                .decorations(false)
                // Oculta en bandeja/PiP: Dart sigue sondeando el estado del PiP.
                .background_throttling(tauri::utils::config::BackgroundThrottlingPolicy::Disabled)
                .use_https_scheme(true)
                .additional_browser_args(WEBVIEW2_BROWSER_ARGS)
                .initialization_script(script)
                // La PiP ya NO usa `documentPictureInPicture` (esa ventana la
                // creábamos nosotros): se usa la PiP nativa de `<video>`, que
                // no pasa por aquí. Este handler queda solo para los
                // `window.open` legítimos (popup de login OAuth, anuncios):
                // Tauri ≥2.5 los bloquea por defecto (`InvalidStateError: no
                // window`, tauri#14411), así que se permite y WebView2 crea
                // su propia ventana pop-up.
                .on_new_window(|_url, _features| tauri::webview::NewWindowResponse::Allow)
                .build()?;
            // Cerrar con la X (o Alt+F4) oculta la app en la bandeja.
            // Solo se sale de verdad desde "Salir" en la bandeja o al actualizar.
            let window_for_close = window.clone();
            window.on_window_event(move |event| {
                if let tauri::WindowEvent::CloseRequested { api, .. } = event {
                    if !tray::is_quitting() {
                        api.prevent_close();
                        let _ = window_for_close.hide();
                    }
                }
            });
            let handle = app.handle();
            app.manage(Arc::new(embed_resolver::EmbedResolverState::default()));
            #[cfg(target_os = "windows")]
            {
                if let Ok(hwnd) = window.hwnd() {
                    taskbar::init(&handle, hwnd.0 as isize);
                    smtc::init(&handle, hwnd.0 as isize);
                    media_keys::init(&handle, hwnd.0 as isize);
                }
            }
            tray::init(&handle);
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            commands::get_proxy_info,
            commands::register_media_host,
            embed_resolver::resolve_embed,
            embed_resolver::report_resolved_embed,
            commands::debug_log,
            commands::focus_main_window,
            commands::update_playback_state,
            commands::update_playback_timeline,
            commands::open_oauth_popup,
            update::check_update,
            update::download_update,
            update::get_update_progress,
            update::apply_update
        ])
        .build(tauri::generate_context!())
        .expect("error while running AurisTV");

    app.run(|handle, event| {
        if let RunEvent::Exit = event {
            keep_awake::release();
            if let Some(state) = handle.try_state::<Arc<ProxyState>>() {
                state.abort_server();
            }
        }
    });
}
