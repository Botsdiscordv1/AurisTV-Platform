//! Teclas multimedia globales de Windows (Play/Pausa, Siguiente, Anterior).
//!
//! Se registran con `RegisterHotKey` sobre la ventana principal, así que
//! funcionan aunque AurisTV no tenga el foco. La acción se reenvía a la capa JS
//! con el mismo canal que SMTC y la barra de tareas (`taskbar-media-action`).

use tauri::{AppHandle, Emitter};
use windows::Win32::{
    Foundation::{HWND, LPARAM, LRESULT, WPARAM},
    UI::{
        Input::KeyboardAndMouse::{RegisterHotKey, UnregisterHotKey, MOD_NOREPEAT},
        Shell::{DefSubclassProc, SetWindowSubclass},
        WindowsAndMessaging::{WM_HOTKEY, WM_NCDESTROY},
    },
};

const MAIN_WINDOW: &str = "main";
const SUBCLASS_ID: usize = 0xC0DE_7A8C;

const HK_PLAY_PAUSE: i32 = 1;
const HK_NEXT: i32 = 2;
const HK_PREV: i32 = 3;

/// Virtual-key codes de las teclas multimedia (WinUser.h).
const VK_MEDIA_NEXT_TRACK: u32 = 0xB0;
const VK_MEDIA_PREV_TRACK: u32 = 0xB1;
const VK_MEDIA_PLAY_PAUSE: u32 = 0xB3;

struct SubclassData {
    app: AppHandle,
}

unsafe extern "system" fn subclass_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
    _uid: usize,
    data: usize,
) -> LRESULT {
    if msg == WM_HOTKEY {
        let action = match wparam.0 as i32 {
            HK_PLAY_PAUSE => Some("toggle_play"),
            HK_NEXT => Some("next"),
            HK_PREV => Some("prev"),
            _ => None,
        };
        if let Some(action) = action {
            if let Some(data_ptr) = (data as *const SubclassData).as_ref() {
                let _ = data_ptr
                    .app
                    .emit_to(MAIN_WINDOW, "taskbar-media-action", action);
            }
            return LRESULT(0);
        }
    }
    if msg == WM_NCDESTROY {
        for id in [HK_PLAY_PAUSE, HK_NEXT, HK_PREV] {
            let _ = UnregisterHotKey(hwnd, id);
        }
        if data != 0 {
            let _ = Box::from_raw(data as *mut SubclassData);
        }
    }
    DefSubclassProc(hwnd, msg, wparam, lparam)
}

/// Registra las teclas multimedia sobre la ventana principal.
pub fn init(app: &AppHandle, hwnd_raw: isize) {
    unsafe {
        let hwnd = HWND(hwnd_raw as *mut _);
        for (id, vk) in [
            (HK_PLAY_PAUSE, VK_MEDIA_PLAY_PAUSE),
            (HK_NEXT, VK_MEDIA_NEXT_TRACK),
            (HK_PREV, VK_MEDIA_PREV_TRACK),
        ] {
            if let Err(err) = RegisterHotKey(hwnd, id, MOD_NOREPEAT, vk) {
                // Otra app puede tener la tecla capturada; no es fatal.
                eprintln!("[media_keys] no se pudo registrar la tecla {id}: {err}");
            }
        }

        let data = Box::into_raw(Box::new(SubclassData { app: app.clone() }));
        if !SetWindowSubclass(hwnd, Some(subclass_proc), SUBCLASS_ID, data as usize).as_bool() {
            let _ = Box::from_raw(data);
            for id in [HK_PLAY_PAUSE, HK_NEXT, HK_PREV] {
                let _ = UnregisterHotKey(hwnd, id);
            }
        }
    }
}
