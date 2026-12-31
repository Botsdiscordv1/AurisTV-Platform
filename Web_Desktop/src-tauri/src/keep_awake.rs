//! Mantiene la pantalla y el sistema despiertos mientras se reproduce contenido.
//!
//! Usa `SetThreadExecutionState` con `ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED`
//! mientras `playing` es true y vuelve a `ES_CONTINUOUS` al pausar o cerrar.

use std::sync::atomic::{AtomicBool, Ordering};

use windows::Win32::System::Power::{
    SetThreadExecutionState, ES_CONTINUOUS, ES_DISPLAY_REQUIRED, ES_SYSTEM_REQUIRED,
};

static ACTIVE: AtomicBool = AtomicBool::new(false);

/// Activa o desactiva el bloqueo de suspensión/apagado de pantalla.
pub fn set_playing(playing: bool) {
    if ACTIVE.swap(playing, Ordering::SeqCst) == playing {
        return;
    }
    unsafe {
        if playing {
            SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED);
        } else {
            SetThreadExecutionState(ES_CONTINUOUS);
        }
    }
}

/// Libera el bloqueo al cerrar la app.
pub fn release() {
    if ACTIVE.swap(false, Ordering::SeqCst) {
        unsafe {
            SetThreadExecutionState(ES_CONTINUOUS);
        }
    }
}
