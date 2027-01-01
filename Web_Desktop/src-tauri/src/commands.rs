//! Comandos Tauri expuestos a la capa JS de escritorio.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use serde::Serialize;
use tauri::State;

use crate::state::ProxyState;

/// Etiqueta de la ventana PiP abierta (p. ej. `pip-0`). La escribe
/// `main.rs::on_new_window` al crearla y la lee `auris_pip.js` para poder
/// arrastrarla (`plugin:window|start_dragging` necesita la etiqueta porque el
/// comando corre en la ventana principal, no en la hija).
static PIP_LABEL: Mutex<String> = Mutex::new(String::new());

pub fn set_pip_label(label: String) {
    *PIP_LABEL.lock().unwrap_or_else(|e| e.into_inner()) = label;
}

#[tauri::command]
pub fn pip_window_label() -> String {
    PIP_LABEL.lock().unwrap_or_else(|e| e.into_inner()).clone()
}

#[derive(Serialize)]
pub struct ProxyInfo {
    pub port: u16,
    pub token: String,
}

#[tauri::command]
pub fn get_proxy_info(state: State<'_, Arc<ProxyState>>) -> ProxyInfo {
    ProxyInfo {
        port: state.port(),
        token: state.token().to_string(),
    }
}

#[tauri::command]
pub fn register_media_host(
    state: State<'_, Arc<ProxyState>>,
    url: String,
    headers: HashMap<String, String>,
) -> Result<String, String> {
    state.register_media_host(&url, headers)
}

/// Log de la página JS a la consola del proceso: en un `.exe` de debug el
/// subsistema es `console`, así que `println!` se ve en la terminal donde se
/// lanza. Lo usa `auris_desktop.js` para reenviar `console.*` (fallos del PiP).
#[tauri::command]
pub fn debug_log(level: String, message: String) {
    println!("[js:{level}] {message}");
}

#[tauri::command]
pub fn update_playback_state(
    app: tauri::AppHandle,
    state: State<'_, Arc<ProxyState>>,
    is_playing: bool,
    title: String,
    subtitle: Option<String>,
    cover_url: Option<String>,
    position: Option<f64>,
    duration: Option<f64>,
) {
    state.set_playback_state(is_playing, title.clone());
    crate::keep_awake::set_playing(is_playing);
    state.set_subtitle(subtitle.clone());
    state.set_cover_url(cover_url.clone());
    let display_title = if title.trim().is_empty() {
        "AurisTV".to_string()
    } else {
        format!("{title} — AurisTV")
    };
    crate::taskbar::set_window_title(&app, &display_title);
    crate::taskbar::update_taskbar_icon(is_playing);
    crate::tray::update_play_label(&app, is_playing);
    #[cfg(target_os = "windows")]
    {
        let cover = cover_url.as_deref().filter(|u| !u.trim().is_empty());
        let display_title = if title.trim().is_empty() {
            "AurisTV".to_string()
        } else {
            title.clone()
        };
        let sub = subtitle.as_deref().filter(|s| !s.trim().is_empty());
        crate::smtc::update(is_playing, &display_title, sub, cover, position, duration);
    }
}

// Async: crear una ventana desde un comando síncrono bloquea el hilo principal.
#[tauri::command]
pub async fn open_oauth_popup(app: tauri::AppHandle, url: String) -> Result<(), String> {
    crate::oauth::open_oauth_popup(&app, &url)
}

/// Actualiza solo la posición/duración que muestra el volante de medios de
/// Windows (~1 Hz desde el JS). No toca metadatos ni miniatura.
#[tauri::command]
pub fn update_playback_timeline(position: f64, duration: f64) {
    #[cfg(target_os = "windows")]
    {
        crate::smtc::set_timeline(position, duration);
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = (position, duration);
    }
}