//! Comandos Tauri expuestos a la capa JS de escritorio.

use std::collections::HashMap;
use std::sync::Arc;

use serde::Serialize;
use tauri::{Manager, State};

use crate::state::ProxyState;

#[derive(Serialize)]
pub struct ProxyInfo {
    pub port: u16,
    pub token: String,
}

/// Devuelve el foco —y el primer plano— a la ventana principal.
///
/// Se llama al cerrar la PiP. Windows solo acepta `SetForegroundWindow` del
/// proceso que recibió la última entrada del usuario y, al salir de la PiP,
/// esa entrada fue del navegador: sin este truco la ventana principal se
/// quedaba detrás de la app que el usuario tuviera abierta.
#[tauri::command]
pub fn focus_main_window(app: tauri::AppHandle) {
    let Some(win) = app.get_webview_window(crate::MAIN_WINDOW) else {
        eprintln!("[pip] focus_main: no hay ventana principal");
        return;
    };
    let _ = win.unminimize();
    let _ = win.set_focus();
    #[cfg(windows)]
    if let Ok(hwnd) = win.hwnd() {
        bring_to_front(hwnd.0 as isize);
    }
}

/// `ShowWindow` + `BringWindowToTop` + `SetForegroundWindow`, compartiendo la
/// cola de entrada con el hilo que ahora tiene el foco (`AttachThreadInput`),
/// que es el único modo de saltarse el bloqueo de primer plano de Windows.
#[cfg(windows)]
fn bring_to_front(raw: isize) {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::System::Threading::{AttachThreadInput, GetCurrentThreadId};
    use windows::Win32::UI::WindowsAndMessaging::{
        BringWindowToTop, GetForegroundWindow, GetWindowThreadProcessId, IsIconic, SetForegroundWindow,
        ShowWindow, SW_RESTORE, SW_SHOW,
    };

    unsafe {
        let hwnd = HWND(raw as *mut _);
        if IsIconic(hwnd).as_bool() {
            let _ = ShowWindow(hwnd, SW_RESTORE);
        } else {
            let _ = ShowWindow(hwnd, SW_SHOW);
        }

        let fg = GetForegroundWindow();
        let fg_tid = if fg != hwnd {
            GetWindowThreadProcessId(fg, None)
        } else {
            0
        };
        let cur_tid = GetCurrentThreadId();
        let attached =
            fg_tid != 0 && fg_tid != cur_tid && AttachThreadInput(fg_tid, cur_tid, true).as_bool();

        let top = BringWindowToTop(hwnd).is_ok();
        let focused = SetForegroundWindow(hwnd).as_bool();

        if attached {
            let _ = AttachThreadInput(fg_tid, cur_tid, false);
        }
        eprintln!("[pip] focus_main hwnd={raw:#x} top={top} focused={focused}");
    }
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