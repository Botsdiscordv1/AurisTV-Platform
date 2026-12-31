//! Actualizador automático para Windows.
//!
//! Al abrir, la app consulta la última release publicada en GitHub Releases.
//! Si la versión es mayor que la actual (`Cargo.toml`), descarga
//! `AurisTV-Windows-x64.exe` a `%TEMP%\AurisTV-update` y, al terminar,
//! reemplaza el ejecutable en uso y reinicia la app mediante un script `.cmd`.

use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Duration;

use serde::Serialize;
use tauri::AppHandle;

const RELEASES_API: &str =
    "https://api.github.com/repos/Botsdiscordv1/AurisTV-Platform/releases/latest";
const WINDOWS_ASSET: &str = "AurisTV-Windows-x64.exe";
const CURRENT_VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Clone, Serialize)]
pub struct UpdateInfo {
    pub version: String,
    pub current_version: String,
    pub notes: String,
    pub release_url: String,
    pub asset_name: String,
    pub asset_url: String,
    pub asset_size: u64,
}

#[derive(Clone, Serialize)]
pub struct UpdateProgress {
    /// `idle` | `downloading` | `ready` | `error`
    pub state: String,
    pub received: u64,
    pub total: u64,
    pub error: Option<String>,
}

impl UpdateProgress {
    const fn idle() -> Self {
        Self {
            state: String::new(),
            received: 0,
            total: 0,
            error: None,
        }
    }
}

static PROGRESS: Mutex<UpdateProgress> = Mutex::new(UpdateProgress::idle());
static LATEST: Mutex<Option<UpdateInfo>> = Mutex::new(None);

fn set_progress(progress: UpdateProgress) {
    if let Ok(mut guard) = PROGRESS.lock() {
        *guard = progress;
    }
}

fn update_dir() -> PathBuf {
    std::env::temp_dir().join("AurisTV-update")
}

fn is_newer(current: &str, latest: &str) -> bool {
    fn parse(value: &str) -> Vec<u64> {
        let clean = value.trim().trim_start_matches(['v', 'V']);
        let core = clean.split(['-', '+']).next().unwrap_or("");
        core.split('.')
            .map(|part| part.trim().parse::<u64>().unwrap_or(0))
            .collect()
    }

    let current = parse(current);
    let latest = parse(latest);
    let len = current.len().max(latest.len());
    for i in 0..len {
        let c = current.get(i).copied().unwrap_or(0);
        let l = latest.get(i).copied().unwrap_or(0);
        if l > c {
            return true;
        }
        if l < c {
            return false;
        }
    }
    false
}

fn github_client(timeout_secs: u64) -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .user_agent(format!("AurisTV/{CURRENT_VERSION}"))
        .connect_timeout(Duration::from_secs(15))
        .timeout(Duration::from_secs(timeout_secs))
        .build()
        .map_err(|e| e.to_string())
}

/// Consulta la última release y devuelve `Some` solo si hay una versión nueva
/// con ejecutable de Windows. Guarda el resultado para `download_update`.
#[tauri::command]
pub async fn check_update() -> Result<Option<UpdateInfo>, String> {
    let client = github_client(15)?;
    let response = client
        .get(RELEASES_API)
        .header("Accept", "application/vnd.github+json")
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !response.status().is_success() {
        return Err(format!("GitHub respondió {}", response.status()));
    }
    let text = response.text().await.map_err(|e| e.to_string())?;
    let body: serde_json::Value =
        serde_json::from_str(&text).map_err(|e| format!("Respuesta inválida de GitHub: {e}"))?;
    let tag = body.get("tag_name").and_then(|v| v.as_str()).unwrap_or("");
    let latest = tag.trim().trim_start_matches(['v', 'V']);
    if latest.is_empty() || !is_newer(CURRENT_VERSION, latest) {
        return Ok(None);
    }

    let notes = body
        .get("body")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    let release_url = body
        .get("html_url")
        .and_then(|v| v.as_str())
        .unwrap_or("https://github.com/Botsdiscordv1/AurisTV-Platform/releases/latest")
        .to_string();

    let assets = body
        .get("assets")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();

    let mut chosen: Option<(String, String, u64)> = None;
    for asset in &assets {
        let name = asset.get("name").and_then(|v| v.as_str()).unwrap_or("");
        let url = asset
            .get("browser_download_url")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if name == WINDOWS_ASSET && !url.is_empty() {
            let size = asset.get("size").and_then(|v| v.as_u64()).unwrap_or(0);
            chosen = Some((name.to_string(), url.to_string(), size));
            break;
        }
    }
    if chosen.is_none() {
        for asset in &assets {
            let name = asset.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let url = asset
                .get("browser_download_url")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if name.to_lowercase().ends_with(".exe") && !url.is_empty() {
                let size = asset.get("size").and_then(|v| v.as_u64()).unwrap_or(0);
                chosen = Some((name.to_string(), url.to_string(), size));
                break;
            }
        }
    }

    let Some((asset_name, asset_url, asset_size)) = chosen else {
        return Ok(None);
    };

    let info = UpdateInfo {
        version: latest.to_string(),
        current_version: CURRENT_VERSION.to_string(),
        notes,
        release_url,
        asset_name,
        asset_url,
        asset_size,
    };
    if let Ok(mut guard) = LATEST.lock() {
        *guard = Some(info.clone());
    }
    Ok(Some(info))
}

/// Inicia la descarga en segundo plano. El avance se consulta con
/// `get_update_progress`.
#[tauri::command]
pub fn download_update() -> Result<(), String> {
    let info = LATEST
        .lock()
        .ok()
        .and_then(|guard| guard.clone())
        .ok_or_else(|| "No hay una actualización disponible.".to_string())?;
    {
        let mut guard = PROGRESS.lock().map_err(|_| "estado ocupado".to_string())?;
        if guard.state == "downloading" {
            return Err("La descarga ya está en curso.".to_string());
        }
        *guard = UpdateProgress {
            state: "downloading".to_string(),
            received: 0,
            total: info.asset_size,
            error: None,
        };
    }

    tauri::async_runtime::spawn(async move {
        match download_to_file(&info).await {
            Ok(()) => {
                set_progress(UpdateProgress {
                    state: "ready".to_string(),
                    received: info.asset_size,
                    total: info.asset_size,
                    error: None,
                });
            }
            Err(error) => {
                set_progress(UpdateProgress {
                    state: "error".to_string(),
                    received: 0,
                    total: info.asset_size,
                    error: Some(error),
                });
            }
        }
    });
    Ok(())
}

async fn download_to_file(info: &UpdateInfo) -> Result<(), String> {
    let dir = update_dir();
    fs::create_dir_all(&dir).map_err(|e| format!("No se pudo crear la carpeta: {e}"))?;
    let target = dir.join(&info.asset_name);
    let tmp = dir.join(format!("{}.part", info.asset_name));
    let _ = fs::remove_file(&tmp);

    let client = github_client(600)?;
    let mut response = client
        .get(&info.asset_url)
        .send()
        .await
        .map_err(|e| format!("No se pudo conectar: {e}"))?;
    if !response.status().is_success() {
        return Err(format!("El servidor respondió {}", response.status()));
    }
    let total = response.content_length().unwrap_or(info.asset_size);

    let mut file = File::create(&tmp).map_err(|e| format!("No se pudo crear el archivo: {e}"))?;
    let mut received: u64 = 0;
    set_progress(UpdateProgress {
        state: "downloading".to_string(),
        received: 0,
        total,
        error: None,
    });
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|e| format!("Descarga interrumpida: {e}"))?
    {
        file.write_all(&chunk)
            .map_err(|e| format!("No se pudo escribir el archivo: {e}"))?;
        received += chunk.len() as u64;
        set_progress(UpdateProgress {
            state: "downloading".to_string(),
            received,
            total,
            error: None,
        });
    }
    file.flush().map_err(|e| e.to_string())?;
    drop(file);

    // Verificar la cabecera PE (`MZ`) para no instalar una página de error.
    let mut head = [0u8; 2];
    File::open(&tmp)
        .and_then(|mut f| f.read_exact(&mut head))
        .map_err(|_| "El archivo descargado está incompleto.".to_string())?;
    if &head != b"MZ" {
        let _ = fs::remove_file(&tmp);
        return Err("El archivo descargado no es un ejecutable válido.".to_string());
    }

    fs::rename(&tmp, &target).map_err(|e| format!("No se pudo guardar la actualización: {e}"))?;
    Ok(())
}

/// Estado actual de la descarga (lo consulta el diálogo de la app).
#[tauri::command]
pub fn get_update_progress() -> UpdateProgress {
    PROGRESS
        .lock()
        .map(|guard| guard.clone())
        .unwrap_or_else(|_| UpdateProgress::idle())
}

/// Reemplaza el ejecutable actual por el descargado y reinicia la app.
///
/// Windows no permite sobrescribir un `.exe` en uso, así que se lanza un
/// script `.cmd` oculto que espera a que este proceso termine, mueve el nuevo
/// ejecutable sobre el actual, lo abre y se borra a sí mismo.
#[tauri::command]
pub fn apply_update(app: AppHandle) -> Result<(), String> {
    let info = LATEST
        .lock()
        .ok()
        .and_then(|guard| guard.clone())
        .ok_or_else(|| "No hay una actualización disponible.".to_string())?;
    let new_exe = update_dir().join(&info.asset_name);
    if !new_exe.is_file() {
        return Err("La actualización todavía no está descargada.".to_string());
    }
    let old_exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let script_path = update_dir().join("apply-update.cmd");
    let pid = std::process::id();
    let script = format!(
        "@echo off\r\nsetlocal\r\nset \"OLD={old}\"\r\nset \"NEW={new}\"\r\nset \"PID={pid}\"\r\nset WAIT=0\r\n:wait\r\ntasklist /FI \"PID eq %PID%\" /NH 2>nul | find \"%PID%\" >nul\r\nif not errorlevel 1 (\r\n  set /a WAIT+=1\r\n  if %WAIT% GEQ 60 exit /b 1\r\n  timeout /t 1 /nobreak >nul\r\n  goto wait\r\n)\r\nset TRIES=0\r\n:move\r\nmove /Y \"%NEW%\" \"%OLD%\" >nul 2>&1\r\nif not errorlevel 1 goto done\r\nset /a TRIES+=1\r\nif %TRIES% GEQ 30 exit /b 1\r\ntimeout /t 1 /nobreak >nul\r\ngoto move\r\n:done\r\nstart \"\" \"%OLD%\"\r\n(goto) 2>nul & del \"%~f0\"\r\n",
        old = old_exe.display(),
        new = new_exe.display(),
    );
    fs::write(&script_path, script).map_err(|e| format!("No se pudo preparar la instalación: {e}"))?;

    let mut command = std::process::Command::new("cmd");
    command.arg("/C").arg(&script_path);
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        command.creation_flags(CREATE_NO_WINDOW);
    }
    command
        .spawn()
        .map_err(|e| format!("No se pudo iniciar la instalación: {e}"))?;

    // Cierra la app para que el script pueda reemplazar el ejecutable.
    crate::tray::quit(&app);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::is_newer;

    #[test]
    fn compares_versions() {
        assert!(is_newer("1.1.7", "1.1.8"));
        assert!(is_newer("1.1.7", "v1.2.0"));
        assert!(is_newer("1.1.7", "2.0"));
        assert!(is_newer("1.9.9", "1.10.0"));
        assert!(!is_newer("1.1.7", "1.1.7"));
        assert!(!is_newer("1.1.7", "v1.1.6"));
        assert!(!is_newer("1.1.7", "1.1.7+18"));
        assert!(!is_newer("1.2.0", "1.1.9"));
    }
}
