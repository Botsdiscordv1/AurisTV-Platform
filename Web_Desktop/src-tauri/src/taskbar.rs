//! Barra de tareas de Windows: botones Anterior / Play-Pausa / Siguiente bajo la
//! miniatura de la ventana, mediante `ITaskbarList3`. Ver plan Fase 4.

#![cfg_attr(debug_assertions, allow(dead_code))]

use std::sync::atomic::{AtomicIsize, AtomicU32, Ordering};

use tauri::{AppHandle, Emitter, Manager};
use windows::{
    core::w,
    Win32::{
        Foundation::{HWND, LPARAM, LRESULT, WPARAM},
        System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED},
        UI::{
            Shell::{
                DefSubclassProc, ITaskbarList3, SetWindowSubclass, TaskbarList,
                THBN_CLICKED, THB_FLAGS, THB_ICON, THB_TOOLTIP, THUMBBUTTON, THUMBBUTTONFLAGS,
                THUMBBUTTONMASK,
            },
            WindowsAndMessaging::{
                CreateIconFromResourceEx, DestroyIcon, RegisterWindowMessageW, HICON, LR_DEFAULTCOLOR,
                WM_COMMAND, WM_NCDESTROY,
            },
        },
    },
};

static PREV_ICO: &[u8] = include_bytes!("../icons/windows/prev.ico");
static PLAY_ICO: &[u8] = include_bytes!("../icons/windows/play.ico");
static PAUSE_ICO: &[u8] = include_bytes!("../icons/windows/pause.ico");
static NEXT_ICO: &[u8] = include_bytes!("../icons/windows/next.ico");

const BTN_PREV: u32 = 0xE001;
const BTN_PLAY: u32 = 0xE002;
const BTN_NEXT: u32 = 0xE003;

const SUBCLASS_ID: usize = 0xC0DE_7A8B;

static TASKBAR_PTR: AtomicIsize = AtomicIsize::new(0);
static HWND_VAL: AtomicIsize = AtomicIsize::new(0);

static HICON_PREV: AtomicIsize = AtomicIsize::new(0);
static HICON_PLAY: AtomicIsize = AtomicIsize::new(0);
static HICON_PAUSE: AtomicIsize = AtomicIsize::new(0);
static HICON_NEXT: AtomicIsize = AtomicIsize::new(0);

static TASKBAR_BUTTON_CREATED_MSG: AtomicU32 = AtomicU32::new(0);

const MAIN_WINDOW: &str = "main";

unsafe fn load_icon_from_memory(bytes: &[u8]) -> HICON {
    if bytes.len() < 6 {
        return HICON::default();
    }
    let count = u16::from_le_bytes([bytes[4], bytes[5]]) as usize;
    if count == 0 || bytes.len() < 6 + count * 16 {
        return HICON::default();
    }
    let mut best_idx = 0usize;
    let mut best_bpp = 0u16;
    for i in 0..count {
        let base = 6 + i * 16;
        let bpp = u16::from_le_bytes([bytes[base + 6], bytes[base + 7]]);
        if bpp >= best_bpp {
            best_bpp = bpp;
            best_idx = i;
        }
    }
    let entry = &bytes[6 + best_idx * 16..];
    let img_size = u32::from_le_bytes(entry[8..12].try_into().unwrap_or([0; 4]));
    let img_offset = u32::from_le_bytes(entry[12..16].try_into().unwrap_or([0; 4])) as usize;
    if img_size == 0 || img_offset + img_size as usize > bytes.len() {
        return HICON::default();
    }
    CreateIconFromResourceEx(
        &bytes[img_offset..img_offset + img_size as usize],
        true,
        0x0003_0000,
        0,
        0,
        LR_DEFAULTCOLOR,
    )
    .unwrap_or_default()
}

fn copy_tip(dest: &mut [u16], src: &str) {
    let wide: Vec<u16> = src.encode_utf16().chain(std::iter::once(0)).collect();
    let len = wide.len().min(dest.len());
    dest[..len].copy_from_slice(&wide[..len]);
}

unsafe fn make_buttons(h_prev: HICON, h_play: HICON, h_next: HICON) -> [THUMBBUTTON; 3] {
    let mask = THUMBBUTTONMASK(THB_ICON.0 | THB_TOOLTIP.0 | THB_FLAGS.0);
    let flags = THUMBBUTTONFLAGS(0);
    let mut prev = THUMBBUTTON {
        dwMask: mask,
        iId: BTN_PREV,
        hIcon: h_prev,
        dwFlags: flags,
        ..Default::default()
    };
    copy_tip(&mut prev.szTip, "Anterior");
    let mut play = THUMBBUTTON {
        dwMask: mask,
        iId: BTN_PLAY,
        hIcon: h_play,
        dwFlags: flags,
        ..Default::default()
    };
    copy_tip(&mut play.szTip, "Reproducir");
    let mut next = THUMBBUTTON {
        dwMask: mask,
        iId: BTN_NEXT,
        hIcon: h_next,
        dwFlags: flags,
        ..Default::default()
    };
    copy_tip(&mut next.szTip, "Siguiente");
    [prev, play, next]
}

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
    let tb_created = TASKBAR_BUTTON_CREATED_MSG.load(Ordering::SeqCst);
    if tb_created != 0 && msg == tb_created {
        add_thumb_buttons();
        return LRESULT(0);
    }
    if msg == WM_COMMAND {
        let id = (wparam.0 & 0xFFFF) as u32;
        let hi = (wparam.0 >> 16) & 0xFFFF;
        if hi == THBN_CLICKED as usize {
            let action = match id {
                BTN_PREV => Some("prev"),
                BTN_PLAY => Some("toggle_play"),
                BTN_NEXT => Some("next"),
                _ => None,
            };
            if let Some(a) = action {
                if let Some(data_ptr) = (data as *const SubclassData).as_ref() {
                    let _ = data_ptr.app.emit_to(MAIN_WINDOW, "taskbar-media-action", a);
                }
            }
        }
    }
    if msg == WM_NCDESTROY {
        if data != 0 {
            let _ = Box::from_raw(data as *mut SubclassData);
        }
        let taskbar_raw = TASKBAR_PTR.swap(0, Ordering::SeqCst);
        if taskbar_raw != 0 {
            drop(Box::from_raw(taskbar_raw as *mut ITaskbarList3));
        }
        HWND_VAL.store(0, Ordering::SeqCst);
        for cell in [&HICON_PREV, &HICON_PLAY, &HICON_PAUSE, &HICON_NEXT] {
            let h = cell.swap(0, Ordering::SeqCst);
            if h != 0 {
                let _ = DestroyIcon(HICON(h as *mut _));
            }
        }
    }
    DefSubclassProc(hwnd, msg, wparam, lparam)
}

unsafe fn add_thumb_buttons() {
    let taskbar_raw = TASKBAR_PTR.load(Ordering::SeqCst);
    let hwnd_raw = HWND_VAL.load(Ordering::SeqCst);
    if taskbar_raw == 0 || hwnd_raw == 0 {
        return;
    }
    let h_prev = HICON_PREV.load(Ordering::SeqCst);
    let h_play = HICON_PLAY.load(Ordering::SeqCst);
    let h_next = HICON_NEXT.load(Ordering::SeqCst);
    if h_prev == 0 || h_play == 0 || h_next == 0 {
        return;
    }
    let taskbar = &*(taskbar_raw as *const ITaskbarList3);
    let hwnd = HWND(hwnd_raw as *mut _);
    let _ = taskbar.HrInit();
    let buttons = make_buttons(
        HICON(h_prev as *mut _),
        HICON(h_play as *mut _),
        HICON(h_next as *mut _),
    );
    let _ = taskbar.ThumbBarAddButtons(hwnd, &buttons);
}

pub fn init(app: &AppHandle, hwnd_raw: isize) {
    unsafe {
        let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        let hwnd = HWND(hwnd_raw as *mut _);
        let taskbar: ITaskbarList3 = match CoCreateInstance(&TaskbarList, None, CLSCTX_INPROC_SERVER) {
            Ok(t) => t,
            Err(_) => return,
        };
        if taskbar.HrInit().is_err() {
            return;
        }
        let h_prev = load_icon_from_memory(PREV_ICO);
        let h_play = load_icon_from_memory(PLAY_ICO);
        let h_pause = load_icon_from_memory(PAUSE_ICO);
        let h_next = load_icon_from_memory(NEXT_ICO);

        HICON_PREV.store(h_prev.0 as isize, Ordering::SeqCst);
        HICON_PLAY.store(h_play.0 as isize, Ordering::SeqCst);
        HICON_PAUSE.store(h_pause.0 as isize, Ordering::SeqCst);
        HICON_NEXT.store(h_next.0 as isize, Ordering::SeqCst);

        let tb_msg = RegisterWindowMessageW(w!("TaskbarButtonCreated"));
        TASKBAR_BUTTON_CREATED_MSG.store(tb_msg, Ordering::SeqCst);

        let raw = Box::into_raw(Box::new(taskbar));
        TASKBAR_PTR.store(raw as isize, Ordering::SeqCst);
        HWND_VAL.store(hwnd_raw, Ordering::SeqCst);

        let data = Box::into_raw(Box::new(SubclassData { app: app.clone() }));
        if !SetWindowSubclass(hwnd, Some(subclass_proc), SUBCLASS_ID, data as usize).as_bool() {
            let _ = Box::from_raw(data);
        }
    }
}

pub fn update_taskbar_icon(is_playing: bool) {
    let taskbar_raw = TASKBAR_PTR.load(Ordering::SeqCst);
    let hwnd_raw = HWND_VAL.load(Ordering::SeqCst);
    if taskbar_raw == 0 || hwnd_raw == 0 {
        return;
    }
    let icon_raw = if is_playing {
        HICON_PAUSE.load(Ordering::SeqCst)
    } else {
        HICON_PLAY.load(Ordering::SeqCst)
    };
    if icon_raw == 0 {
        return;
    }
    unsafe {
        let taskbar = &*(taskbar_raw as *const ITaskbarList3);
        let hwnd = HWND(hwnd_raw as *mut _);
        let mut btn = THUMBBUTTON {
            dwMask: THUMBBUTTONMASK(THB_ICON.0 | THB_TOOLTIP.0 | THB_FLAGS.0),
            iId: BTN_PLAY,
            hIcon: HICON(icon_raw as *mut _),
            dwFlags: THUMBBUTTONFLAGS(0),
            ..Default::default()
        };
        copy_tip(&mut btn.szTip, if is_playing { "Pausar" } else { "Reproducir" });
        let btns = [btn];
        let _ = taskbar.ThumbBarUpdateButtons(hwnd, &btns);
    }
}

pub fn set_window_title(app: &AppHandle, title: &str) {
    if let Some(window) = app.get_webview_window(MAIN_WINDOW) {
        let _ = window.set_title(title);
    }
}