#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::path::{Path, PathBuf};

#[cfg(target_os = "windows")]
use std::os::windows::process::CommandExt;

fn main() {
  let context = tauri::generate_context!();
  let backend_script = resolve_backend_script(&context);

  tauri::Builder::default()
    .setup(move |_| {
      if let Some(script_path) = backend_script.clone() {
        spawn_backend(&script_path);
      }
      Ok(())
    })
    .run(context)
    .expect("error while running tauri application");
}

fn resolve_backend_script(context: &tauri::Context<tauri::Wry>) -> Option<PathBuf> {
  if let Some(resource_dir) = tauri::api::path::resource_dir(context.package_info(), context.config()) {
    let candidate = resource_dir.join("scripts").join("start-backend.ps1");
    if candidate.exists() {
      return Some(candidate);
    }
  }

  let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
  let dev_candidate = manifest_dir.join("..").join("scripts").join("start-backend.ps1");
  if dev_candidate.exists() {
    return Some(dev_candidate);
  }

  None
}

#[cfg(target_os = "windows")]
fn spawn_backend(script_path: &Path) {
  let mut command = std::process::Command::new("powershell");
  command
    .args(["-ExecutionPolicy", "Bypass", "-File"])
    .arg(script_path)
    .creation_flags(0x08000000);

  let _ = command.spawn();
}

#[cfg(not(target_os = "windows"))]
fn spawn_backend(_script_path: &Path) {}
