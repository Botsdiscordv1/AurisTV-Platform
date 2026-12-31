//! System Media Transport Controls (SMTC) — Controles nativos de medios de Windows.
//!
//! Registra la ventana principal con SMTC, habilita botones play/pause/next/prev,
//! vincula los eventos de los botones a Tauri (`taskbar-media-action`),
//! establece título, subtítulo (artista) y miniatura (cover art),
//! actualiza la línea de tiempo (posición/duración) y garantiza el registro AUMID
//! y del acceso directo en el Menú Inicio de Windows.

use std::sync::Mutex;
use tauri::{AppHandle, Emitter};

use windows::{
    core::{HSTRING, Interface, PCWSTR, PROPVARIANT},
    Foundation::{TypedEventHandler, Uri},
    Media::{
        MediaPlaybackStatus, MediaPlaybackType, SystemMediaTransportControls,
        SystemMediaTransportControlsButton, SystemMediaTransportControlsButtonPressedEventArgs,
        SystemMediaTransportControlsTimelineProperties,
    },
    Storage::Streams::RandomAccessStreamReference,
    Win32::{
        Foundation::HANDLE,
        Storage::EnhancedStorage::PKEY_AppUserModel_ID,
        System::Com::{
            CoCreateInstance, CoTaskMemFree, CLSCTX_INPROC_SERVER, IPersistFile,
        },
        UI::Shell::{
            PropertiesSystem::IPropertyStore, ShellLink, FOLDERID_Programs,
            IShellLinkW, KF_FLAG_DEFAULT, SHGetKnownFolderPath,
            SetCurrentProcessExplicitAppUserModelID,
        },
    },
};

const AUMID: &str = "AurisTV.Desktop";
const MAIN_WINDOW: &str = "main";

static SMTC: Mutex<Option<SystemMediaTransportControls>> = Mutex::new(None);

/// Garantiza que el AUMID esté registrado en el proceso y que el acceso directo
/// en el Menú Inicio exista con el AppUserModelID necesario para que Windows 11/10
/// muestre "AurisTV" con su icono en la notificación multimedia (SMTC).
pub fn preload_aumid_and_shortcut() {
    unsafe {
        // COM debe estar inicializado en este hilo antes de crear el .lnk.
        let _ = windows::Win32::System::Com::CoInitializeEx(
            None,
            windows::Win32::System::Com::COINIT_APARTMENTTHREADED,
        );
        let _ = SetCurrentProcessExplicitAppUserModelID(&HSTRING::from(AUMID));
        ensure_start_menu_shortcut();
    }
}

/// Inicializa SMTC para la ventana principal.
pub fn init(app_handle: &AppHandle, hwnd_raw: isize) {
    let smtc = match get_smtc_for_window(windows::Win32::Foundation::HWND(hwnd_raw as *mut _)) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("Failed to initialize SMTC: {e:?}");
            return;
        }
    };

    let _ = smtc.SetIsPlayEnabled(true);
    let _ = smtc.SetIsPauseEnabled(true);
    let _ = smtc.SetIsNextEnabled(true);
    let _ = smtc.SetIsPreviousEnabled(true);
    let _ = smtc.SetIsEnabled(true);

    if let Ok(updater) = smtc.DisplayUpdater() {
        let _ = updater.SetType(MediaPlaybackType::Music);
        let _ = updater.Update();
    }

    // Registrar handler para los botones del volante nativo de Windows.
    let handle = app_handle.clone();
    let handler = TypedEventHandler::<SystemMediaTransportControls, SystemMediaTransportControlsButtonPressedEventArgs>::new(
        move |_, args| {
            if let Some(args) = args {
                if let Ok(btn) = args.Button() {
                    let action = match btn {
                        SystemMediaTransportControlsButton::Play
                        | SystemMediaTransportControlsButton::Pause => Some("toggle_play"),
                        SystemMediaTransportControlsButton::Next => Some("next"),
                        SystemMediaTransportControlsButton::Previous => Some("prev"),
                        _ => None,
                    };
                    if let Some(act) = action {
                        let _ = handle.emit_to(MAIN_WINDOW, "taskbar-media-action", act);
                    }
                }
            }
            Ok(())
        },
    );

    let _ = smtc.ButtonPressed(&handler);

    if let Ok(mut guard) = SMTC.lock() {
        *guard = Some(smtc);
    }
}

/// Actualiza el estado de reproducción, metadatos, miniatura y línea de tiempo en SMTC.
pub fn update(
    is_playing: bool,
    title: &str,
    subtitle: Option<&str>,
    cover_url: Option<&str>,
    position: Option<f64>,
    duration: Option<f64>,
) {
    let guard = match SMTC.lock() {
        Ok(g) => g,
        Err(_) => return,
    };
    let smtc = match guard.as_ref() {
        Some(s) => s,
        None => return,
    };

    let status = if is_playing {
        MediaPlaybackStatus::Playing
    } else {
        MediaPlaybackStatus::Paused
    };
    let _ = smtc.SetPlaybackStatus(status);

    if let Ok(updater) = smtc.DisplayUpdater() {
        if let Ok(mp) = updater.MusicProperties() {
            let display_title = if title.trim().is_empty() { "AurisTV" } else { title };
            let _ = mp.SetTitle(&HSTRING::from(display_title));
            let sub = subtitle.unwrap_or("");
            let _ = mp.SetArtist(&HSTRING::from(sub));
            let _ = mp.SetAlbumTitle(&HSTRING::from(""));
        }

        if let Some(url) = cover_url {
            let trimmed = url.trim();
            if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
                if let Ok(uri) = Uri::CreateUri(&HSTRING::from(trimmed)) {
                    if let Ok(thumbnail) = RandomAccessStreamReference::CreateFromUri(&uri) {
                        let _ = updater.SetThumbnail(&thumbnail);
                    }
                }
            } else {
                let _ = updater.SetThumbnail(None);
            }
        } else {
            let _ = updater.SetThumbnail(None);
        }
        let _ = updater.Update();
    }

    if let (Some(pos), Some(dur)) = (position, duration) {
        apply_timeline(smtc, pos, dur);
    }
}

/// Actualiza solo la línea de tiempo (posición/duración) del volante de medios.
/// Ligero: no toca metadatos ni miniatura. Se invoca ~1 vez por segundo.
pub fn set_timeline(position: f64, duration: f64) {
    let guard = match SMTC.lock() {
        Ok(g) => g,
        Err(_) => return,
    };
    if let Some(smtc) = guard.as_ref() {
        apply_timeline(smtc, position, duration);
    }
}

fn apply_timeline(smtc: &SystemMediaTransportControls, pos: f64, dur: f64) {
    if !(dur > 0.0 && dur.is_finite() && pos.is_finite()) {
        return;
    }
    if let Ok(timeline) = SystemMediaTransportControlsTimelineProperties::new() {
        let dur_ticks = (dur.max(0.0) * 10_000_000.0) as i64;
        let pos_ticks = (pos.max(0.0).min(dur) * 10_000_000.0) as i64;
        let _ = timeline.SetStartTime(windows::Foundation::TimeSpan { Duration: 0 });
        let _ = timeline.SetEndTime(windows::Foundation::TimeSpan { Duration: dur_ticks });
        let _ = timeline.SetMinSeekTime(windows::Foundation::TimeSpan { Duration: 0 });
        let _ = timeline.SetMaxSeekTime(windows::Foundation::TimeSpan { Duration: dur_ticks });
        let _ = timeline.SetPosition(windows::Foundation::TimeSpan { Duration: pos_ticks });
        let _ = smtc.UpdateTimelineProperties(&timeline);
    }
}

fn get_smtc_for_window(hwnd: windows::Win32::Foundation::HWND) -> windows::core::Result<SystemMediaTransportControls> {
    let interop: windows::Win32::System::WinRT::ISystemMediaTransportControlsInterop =
        windows::core::factory::<SystemMediaTransportControls, windows::Win32::System::WinRT::ISystemMediaTransportControlsInterop>()?;
    unsafe { interop.GetForWindow(hwnd) }
}

/// Construye un `PROPVARIANT` de tipo `VT_LPWSTR` (el tipo canónico de
/// `System.AppUserModel.ID`). `PROPVARIANT::from(&str)` produce `VT_BSTR`, que
/// `IPropertyStore::SetValue` rechaza para esta propiedad.
unsafe fn init_prop_variant_from_string(s: &str) -> windows::core::Result<PROPVARIANT> {
    use windows::core::imp;
    use windows::Win32::System::Com::CoTaskMemAlloc;

    let wide: Vec<u16> = s.encode_utf16().chain(std::iter::once(0)).collect();
    let bytes = wide.len() * std::mem::size_of::<u16>();
    let buf = CoTaskMemAlloc(bytes) as *mut u16;
    if buf.is_null() {
        return Err(windows::Win32::Foundation::E_OUTOFMEMORY.into());
    }
    std::ptr::copy_nonoverlapping(wide.as_ptr(), buf, wide.len());

    Ok(PROPVARIANT::from_raw(imp::PROPVARIANT {
        Anonymous: imp::PROPVARIANT_0 {
            Anonymous: imp::PROPVARIANT_0_0 {
                vt: 31, // VT_LPWSTR
                wReserved1: 0,
                wReserved2: 0,
                wReserved3: 0,
                Anonymous: imp::PROPVARIANT_0_0_0 { pwszVal: buf },
            },
        },
    }))
}

unsafe fn get_start_menu_programs_path() -> Option<std::path::PathBuf> {
    let pwstr = SHGetKnownFolderPath(&FOLDERID_Programs, KF_FLAG_DEFAULT, HANDLE(core::ptr::null_mut())).ok()?;
    let path_str = pwstr.to_string().ok()?;
    CoTaskMemFree(Some(pwstr.0 as *const _));
    Some(std::path::PathBuf::from(path_str))
}

fn ensure_start_menu_shortcut() {
    unsafe {
        let current_exe = match std::env::current_exe() {
            Ok(p) => p,
            Err(_) => return,
        };

        let programs_dir = match get_start_menu_programs_path() {
            Some(p) => p,
            None => return,
        };

        let shortcut_path = programs_dir.join("AurisTV.lnk");
        let shortcut_path_w: Vec<u16> = shortcut_path
            .to_string_lossy()
            .encode_utf16()
            .chain(std::iter::once(0))
            .collect();
        let exe_path_w: Vec<u16> = current_exe
            .to_string_lossy()
            .encode_utf16()
            .chain(std::iter::once(0))
            .collect();

        let link: IShellLinkW = match CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER) {
            Ok(l) => l,
            Err(_) => return,
        };

        let _ = link.SetPath(PCWSTR(exe_path_w.as_ptr()));
        let _ = link.SetIconLocation(PCWSTR(exe_path_w.as_ptr()), 0);

        if let Ok(property_store) = link.cast::<IPropertyStore>() {
            if let Ok(propvar) = init_prop_variant_from_string(AUMID) {
                let _ = property_store.SetValue(&PKEY_AppUserModel_ID, &propvar);
                let _ = property_store.Commit();
            }
        }

        if let Ok(persist_file) = link.cast::<IPersistFile>() {
            let _ = persist_file.Save(PCWSTR(shortcut_path_w.as_ptr()), true);
        }
    }
}
