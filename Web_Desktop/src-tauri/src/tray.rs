//! Bandeja del sistema (system tray) de Windows. Ver plan Fase 4.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;

use tauri::{
    menu::{Menu, MenuItem, PredefinedMenuItem},
    tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent},
    AppHandle, Emitter, Manager, Wry,
};

static PLAY_ITEM: Mutex<Option<MenuItem<Wry>>> = Mutex::new(None);
static QUITTING: AtomicBool = AtomicBool::new(false);

const MAIN_WINDOW: &str = "main";

static PLAY_ITEM_ID: &str = "play_pause";
static SHOW_ITEM_ID: &str = "show_hide";
static QUIT_ITEM_ID: &str = "quit";

pub fn init(app: &AppHandle) {
    let show_item = MenuItem::with_id(app, SHOW_ITEM_ID, "Mostrar/Ocultar AurisTV", true, None::<&str>)
        .expect("show item");
    let play_item = MenuItem::with_id(app, PLAY_ITEM_ID, "Reproducir", true, None::<&str>)
        .expect("play item");
    if let Ok(mut guard) = PLAY_ITEM.lock() {
        *guard = Some(play_item.clone());
    }
    let separator = PredefinedMenuItem::separator(app).expect("separator");
    let quit_item = MenuItem::with_id(app, QUIT_ITEM_ID, "Salir", true, None::<&str>)
        .expect("quit item");

    let menu = Menu::with_items(app, &[&show_item, &play_item, &separator, &quit_item])
        .expect("tray menu");

    let _ = TrayIconBuilder::new()
        .icon(app.default_window_icon().cloned().expect("default icon"))
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| {
            let id = event.id().as_ref();
            if id == SHOW_ITEM_ID {
                if let Some(window) = app.get_webview_window(MAIN_WINDOW) {
                    if window.is_visible().unwrap_or(false) {
                        let _ = window.hide();
                    } else {
                        let _ = window.show();
                        let _ = window.set_focus();
                    }
                }
            } else if id == PLAY_ITEM_ID {
                let _ = app.emit_to(MAIN_WINDOW, "taskbar-media-action", "toggle_play");
            } else if id == QUIT_ITEM_ID {
                quit(app);
            }
        })
        .on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, .. } = event {
                let app = tray.app_handle();
                if let Some(window) = app.get_webview_window(MAIN_WINDOW) {
                    if window.is_visible().unwrap_or(false) {
                        let _ = window.hide();
                    } else {
                        let _ = window.show();
                        let _ = window.set_focus();
                    }
                }
            }
        })
        .build(app);
}

/// Indica si la app está cerrando de verdad (no solo ocultándose a la bandeja).
pub fn is_quitting() -> bool {
    QUITTING.load(Ordering::SeqCst)
}

/// Marca el cierre real y termina la app (desde la bandeja o al actualizar).
pub fn quit(app: &AppHandle) {
    QUITTING.store(true, Ordering::SeqCst);
    app.exit(0);
}

pub fn update_play_label(_app: &AppHandle, is_playing: bool) {
    if let Ok(guard) = PLAY_ITEM.lock() {
        if let Some(item) = guard.as_ref() {
            let _ = item.set_text(if is_playing { "Pausar" } else { "Reproducir" });
        }
    }
}