#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod commands;
mod keep_awake;
mod media_keys;
mod oauth;
mod proxy;
mod smtc;
mod state;
mod taskbar;
mod tray;
mod update;

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

use tauri::{Manager, RunEvent, WebviewUrl, WebviewWindowBuilder};

use state::ProxyState;

pub(crate) const MAIN_WINDOW: &str = "main";

/// Contador para etiquetas únicas de las ventanas PiP (`pip-0`, `pip-1`, …):
/// cada apertura crea una ventana nueva y la anterior ya fue destruida.
static PIP_WINDOW_SEQ: AtomicUsize = AtomicUsize::new(0);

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
            let handle = app.handle().clone();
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
                // Document PiP: `documentPictureInPicture.requestWindow()` pide
                // una ventana hija y Tauri ≥2.5 la bloquea por defecto
                // (`InvalidStateError: no window`, tauri#14411). Con `Allow`,
                // WebView2 crea él mismo una ventana pop-up con barra de
                // direcciones; con `Create` creamos NOSOTROS la ventana con el
                // estilo de mini reproductor: 420x260, siempre encima, sin barra
                // de título y fuera de la barra de tareas.
                .on_new_window(move |url, features| {
                    let label = format!(
                        "pip-{}",
                        PIP_WINDOW_SEQ.fetch_add(1, Ordering::Relaxed)
                    );
                    let builder = WebviewWindowBuilder::new(
                        &handle,
                        label.as_str(),
                        WebviewUrl::External(url),
                    )
                    .title("AurisTV")
                    .inner_size(420.0, 260.0)
                    .min_inner_size(240.0, 135.0)
                    .resizable(true)
                    // Sin barra de título: los botones (expandir/cerrar) y el
                    // arrastre los lleva el propio mini reproductor.
                    .decorations(false)
                    .always_on_top(true)
                    .skip_taskbar(true)
                    .focused(true)
                    .window_features(features);
                    match builder.build() {
                        Ok(pip) => {
                            // Esquina inferior derecha de la pantalla principal.
                            if let Some(main) = handle.get_webview_window(MAIN_WINDOW) {
                                if let Ok(Some(mon)) = main.current_monitor() {
                                    let ws = pip
                                        .outer_size()
                                        .unwrap_or(tauri::PhysicalSize::new(420, 260));
                                    let mp = mon.position();
                                    let ms = mon.size();
                                    let _ = pip.set_position(tauri::PhysicalPosition::new(
                                        mp.x + ms.width as i32 - ws.width as i32 - 16,
                                        mp.y + ms.height as i32 - ws.height as i32 - 16,
                                    ));
                                }
                            }
                            // La etiqueta la pide `auris_pip.js` para arrastrar
                            // la ventana desde su cabecera.
                            commands::set_pip_label(label);
                            tauri::webview::NewWindowResponse::Create { window: pip }
                        }
                        Err(err) => {
                            eprintln!("[pip] no se pudo crear la ventana PiP: {err}");
                            tauri::webview::NewWindowResponse::Deny
                        }
                    }
                })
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
            commands::debug_log,
            commands::pip_window_label,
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
