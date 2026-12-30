#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod commands;
mod oauth;
mod proxy;
mod state;
mod taskbar;
mod tray;

use std::sync::Arc;

use tauri::{Manager, RunEvent, WebviewUrl, WebviewWindowBuilder};

use state::ProxyState;

const MAIN_WINDOW: &str = "main";

fn main() {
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
                "window.__AURIS_DESKTOP__ = {{ port: {port}, token: {token}, origin: location.origin }};\n{desktop_js}"
            );
            let window = WebviewWindowBuilder::new(app, MAIN_WINDOW, WebviewUrl::App("index.html".into()))
                .title("AurisTV")
                .inner_size(1280.0, 720.0)
                .min_inner_size(960.0, 540.0)
                .use_https_scheme(true)
                .initialization_script(script)
                .build()?;
            let handle = app.handle();
            #[cfg(target_os = "windows")]
            {
                if let Ok(hwnd) = window.hwnd() {
                    taskbar::init(&handle, hwnd.0 as isize);
                }
            }
            tray::init(&handle);
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            commands::get_proxy_info,
            commands::register_media_host,
            commands::update_playback_state,
            commands::open_oauth_popup
        ])
        .build(tauri::generate_context!())
        .expect("error while running AurisTV");

    app.run(|handle, event| {
        if let RunEvent::Exit = event {
            if let Some(state) = handle.try_state::<Arc<ProxyState>>() {
                state.abort_server();
            }
        }
    });
}
