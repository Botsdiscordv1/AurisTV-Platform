//! Comandos Tauri expuestos a la capa JS de escritorio.

use std::collections::HashMap;
use std::sync::Arc;

use serde::Serialize;
use tauri::State;

use crate::state::ProxyState;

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