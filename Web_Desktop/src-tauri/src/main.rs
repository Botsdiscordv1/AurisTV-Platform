#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use tauri::{Manager, WebviewUrl, WebviewWindowBuilder};

const MAIN_WINDOW: &str = "main";

fn main() {
    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            if let Some(window) = app.get_webview_window(MAIN_WINDOW) {
                let _ = window.unminimize();
                let _ = window.show();
                let _ = window.set_focus();
            }
        }))
        .setup(|app| {
            WebviewWindowBuilder::new(app, MAIN_WINDOW, WebviewUrl::App("index.html".into()))
                .title("AurisTV")
                .inner_size(1280.0, 720.0)
                .min_inner_size(960.0, 540.0)
                .use_https_scheme(true)
                .initialization_script("window.__AURIS_DESKTOP__ = { origin: location.origin };")
                .build()?;
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running AurisTV");
}
