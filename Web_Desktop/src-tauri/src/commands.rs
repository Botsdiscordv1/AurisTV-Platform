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
pub fn update_playback_state(state: State<'_, Arc<ProxyState>>, is_playing: bool, title: String) {
    state.set_playback_state(is_playing, title);
}

// Async: crear una ventana desde un comando síncrono bloquea el hilo principal.
#[tauri::command]
pub async fn open_oauth_popup(app: tauri::AppHandle, url: String) -> Result<(), String> {
    crate::oauth::open_oauth_popup(&app, &url)
}
