use crate::{config::{AntigravityProfileConfig, Config}, AppState};
use serde::Serialize;
use std::path::Path;
use std::process::{Child, Command};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter, Manager};

pub const LIVE_TARGET: &str = "gemini:antigravity-unified";
pub const LEGACY_TARGET: &str = "gemini:antigravity";
const VAULT_PREFIX: &str = "codenotch:antigravity:";

static CREDENTIAL_LOCK: Mutex<()> = Mutex::new(());
static AUTH_BUSY: AtomicBool = AtomicBool::new(false);
static AUTH_MESSAGE: Mutex<String> = Mutex::new(String::new());
static AUTH_PROFILE_ID: Mutex<Option<String>> = Mutex::new(None);
static AUTH_DEADLINE: AtomicU64 = AtomicU64::new(0);
const NEW_ACCOUNT_SIGN_IN: Duration = Duration::from_secs(5 * 60);
const LOGIN_TIMEOUT: Duration = Duration::from_secs(15 * 60);

#[derive(Clone, Debug)]
pub struct Profile {
    pub id: String,
    pub name: String,
    pub enabled: bool,
    pub address: Option<String>,
}

#[derive(Serialize)]
pub struct AuthState {
    pub busy: bool,
    pub message: String,
    pub profile_id: Option<String>,
    pub deadline: u64,
}

#[derive(Serialize)]
pub struct AccountView {
    pub id: String,
    pub name: String,
    pub address: Option<String>,
    pub enabled: bool,
    pub connected: bool,
    pub status: String,
    pub fetched_at: u64,
    pub backoff_until: u64,
    pub note: String,
}

struct AuthGuard;
impl Drop for AuthGuard {
    fn drop(&mut self) {
        AUTH_BUSY.store(false, Ordering::Release);
    }
}

fn try_acquire_auth() -> Option<AuthGuard> {
    AUTH_BUSY
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
        .ok()
        .map(|_| AuthGuard)
}

pub fn is_auth_busy() -> bool {
    AUTH_BUSY.load(Ordering::Acquire)
}

fn auth_message() -> std::sync::MutexGuard<'static, String> {
    AUTH_MESSAGE.lock().unwrap_or_else(|e| e.into_inner())
}

pub fn auth_state() -> AuthState {
    let message = auth_message().clone();
    let profile_id = AUTH_PROFILE_ID.lock().unwrap_or_else(|e| e.into_inner()).clone();
    AuthState {
        busy: AUTH_BUSY.load(Ordering::Acquire),
        message,
        profile_id,
        deadline: AUTH_DEADLINE.load(Ordering::Acquire),
    }
}

#[tauri::command]
pub fn get_antigravity_auth() -> AuthState {
    auth_state()
}

fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

fn vault_target(id: &str) -> String {
    format!("{VAULT_PREFIX}{id}")
}

#[cfg(windows)]
pub fn read_target_blob(target_name: &str) -> Option<Vec<u8>> {
    use windows::core::PCWSTR;
    use windows::Win32::Security::Credentials::{CredFree, CredReadW, CREDENTIALW, CRED_TYPE_GENERIC};
    let target: Vec<u16> = target_name.encode_utf16().chain(std::iter::once(0)).collect();
    let mut pcred: *mut CREDENTIALW = std::ptr::null_mut();
    unsafe {
        if CredReadW(PCWSTR(target.as_ptr()), CRED_TYPE_GENERIC, 0, &mut pcred).is_err() || pcred.is_null() {
            return None;
        }
        let c = &*pcred;
        let blob = if c.CredentialBlobSize > 0 && !c.CredentialBlob.is_null() {
            std::slice::from_raw_parts(c.CredentialBlob, c.CredentialBlobSize as usize).to_vec()
        } else {
            Vec::new()
        };
        CredFree(pcred as *const core::ffi::c_void);
        if blob.is_empty() { None } else { Some(blob) }
    }
}

#[cfg(not(windows))]
pub fn read_target_blob(_target_name: &str) -> Option<Vec<u8>> {
    None
}

#[cfg(windows)]
pub fn write_target_blob(target_name: &str, user_name: &str, blob: &[u8]) -> Result<(), String> {
    use windows::core::PWSTR;
    use windows::Win32::Security::Credentials::{
        CredWriteW, CREDENTIALW, CRED_PERSIST_LOCAL_MACHINE, CRED_TYPE_GENERIC,
    };
    let mut target: Vec<u16> = target_name.encode_utf16().chain(std::iter::once(0)).collect();
    let mut user: Vec<u16> = user_name.encode_utf16().chain(std::iter::once(0)).collect();
    let mut data = blob.to_vec();
    let cred = CREDENTIALW {
        Type: CRED_TYPE_GENERIC,
        TargetName: PWSTR(target.as_mut_ptr()),
        UserName: PWSTR(user.as_mut_ptr()),
        CredentialBlobSize: data.len() as u32,
        CredentialBlob: data.as_mut_ptr(),
        Persist: CRED_PERSIST_LOCAL_MACHINE,
        ..Default::default()
    };
    unsafe {
        CredWriteW(&cred, 0).map_err(|e| format!("CredWriteW failed: {e}"))
    }
}

#[cfg(not(windows))]
pub fn write_target_blob(_target_name: &str, _user_name: &str, _blob: &[u8]) -> Result<(), String> {
    Err("Windows Credential Manager required".into())
}

#[cfg(windows)]
pub fn delete_target_blob(target_name: &str) {
    use windows::core::PCWSTR;
    use windows::Win32::Security::Credentials::{CredDeleteW, CRED_TYPE_GENERIC};
    let target: Vec<u16> = target_name.encode_utf16().chain(std::iter::once(0)).collect();
    unsafe {
        let _ = CredDeleteW(PCWSTR(target.as_ptr()), CRED_TYPE_GENERIC, 0);
    }
}

#[cfg(not(windows))]
pub fn delete_target_blob(_target_name: &str) {}

fn ensure_session_marker() {
    if let Some(home) = dirs::home_dir() {
        let dir = home.join(".gemini");
        let _ = std::fs::create_dir_all(&dir);
        let marker = dir.join("antigravity-unified-session");
        if !marker.exists() {
            let _ = std::fs::OpenOptions::new().create(true).write(true).open(marker);
        }
    }
}

struct LiveCredentialRestore {
    original: Option<Vec<u8>>,
}

impl Drop for LiveCredentialRestore {
    fn drop(&mut self) {
        if let Some(blob) = &self.original {
            let _ = write_target_blob(LIVE_TARGET, "antigravity-unified", blob);
        } else {
            delete_target_blob(LIVE_TARGET);
        }
    }
}

pub fn has_credential(id: &str) -> bool {
    if id == "default" {
        read_target_blob(LIVE_TARGET).is_some() || read_target_blob(LEGACY_TARGET).is_some()
    } else {
        read_target_blob(&vault_target(id)).is_some()
    }
}

pub fn with_account_credentials<T>(
    id: &str,
    f: impl FnOnce() -> Result<T, String>,
) -> Result<T, String> {
    let _lock = CREDENTIAL_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    if id == "default" {
        return f();
    }
    let Some(account_blob) = read_target_blob(&vault_target(id)) else {
        return Err("needsAuth".into());
    };
    let original = read_target_blob(LIVE_TARGET);
    let _restore = LiveCredentialRestore { original };
    write_target_blob(LIVE_TARGET, "antigravity-unified", &account_blob)?;
    ensure_session_marker();
    let res = f();
    if let Some(updated) = read_target_blob(LIVE_TARGET) {
        if updated != account_blob {
            let _ = write_target_blob(&vault_target(id), id, &updated);
        }
    }
    res
}

fn account_label(address: &str) -> Option<String> {
    let (_, domain) = address.rsplit_once('@')?;
    let first = domain.split('.').next()?;
    if !first.chars().any(char::is_alphabetic) {
        return None;
    }
    let mut chars = first.chars();
    let head = chars.next()?;
    Some(head.to_uppercase().chain(chars).collect())
}

fn display_name(id: &str, address: Option<&str>) -> String {
    match address.and_then(account_label) {
        Some(label) => format!("Antigravity {label}"),
        None if id == "default" => "Antigravity".into(),
        None => format!("Antigravity ({id})"),
    }
}

fn display_names(accounts: &[(String, Option<String>)]) -> Vec<String> {
    if accounts.len() == 1 {
        return vec!["Antigravity".into()];
    }
    let names: Vec<String> = accounts
        .iter()
        .map(|(id, address)| display_name(id, address.as_deref()))
        .collect();
    names
        .iter()
        .zip(accounts)
        .map(|(name, (_, address))| match address {
            Some(address) if names.iter().filter(|other| *other == name).count() > 1 => {
                format!("Antigravity {address}")
            }
            _ => name.clone(),
        })
        .collect()
}

pub fn profiles(cfg: &Config) -> Vec<Profile> {
    let mut raw: Vec<(String, Option<String>, bool)> = Vec::new();
    let def_cfg = cfg.antigravity_profiles.iter().find(|p| p.id == "default");
    raw.push((
        "default".into(),
        def_cfg.and_then(|p| p.address.clone()),
        def_cfg.map(|p| p.enabled).unwrap_or(true),
    ));
    let mut extra: Vec<&AntigravityProfileConfig> = cfg
        .antigravity_profiles
        .iter()
        .filter(|p| p.id != "default" && valid_id(&p.id))
        .collect();
    extra.sort_by(|a, b| a.id.cmp(&b.id));
    for p in extra {
        if has_credential(&p.id) || p.address.is_some() {
            raw.push((p.id.clone(), p.address.clone(), p.enabled));
        }
    }
    let names = display_names(
        &raw.iter()
            .map(|(id, addr, _)| (id.clone(), addr.clone()))
            .collect::<Vec<_>>(),
    );
    raw.into_iter()
        .zip(names)
        .map(|((id, address, enabled), name)| Profile {
            id,
            name,
            enabled,
            address,
        })
        .collect()
}

pub fn update_profile_address(app: &AppHandle, id: &str, address: &str) {
    if address.is_empty() {
        return;
    }
    let st = app.state::<AppState>();
    let mut cfg = st.cfg.lock().unwrap();
    if let Some(p) = cfg.antigravity_profiles.iter_mut().find(|p| p.id == id) {
        if p.address.as_deref() == Some(address) {
            return;
        }
        p.address = Some(address.to_string());
    } else {
        cfg.antigravity_profiles.push(AntigravityProfileConfig {
            id: id.to_string(),
            name: String::new(),
            address: Some(address.to_string()),
            enabled: true,
        });
    }
    let next = cfg.clone();
    drop(cfg);
    let _ = crate::config::save_checked(&next);
    let _ = app.emit("antigravity_accounts_changed", ());
}

#[tauri::command]
pub fn get_antigravity_accounts(app: AppHandle) -> Vec<AccountView> {
    let st = app.state::<AppState>();
    let list = profiles(&st.cfg.lock().unwrap());
    let snap = st.antigravity.lock().unwrap();
    let mut views: Vec<AccountView> = list
        .into_iter()
        .map(|p| {
            let acc = snap.accounts.iter().find(|a| a.id == p.id);
            let status = acc
                .map(|a| a.status.clone())
                .or_else(|| if p.id == "default" { Some(snap.status.clone()) } else { None })
                .unwrap_or_else(|| "needsAuth".into());
            let fetched_at = acc
                .map(|a| a.fetched_at)
                .unwrap_or_else(|| if p.id == "default" { snap.fetched_at } else { 0 });
            let backoff_until = acc
                .map(|a| a.backoff_until)
                .unwrap_or_else(|| if p.id == "default" { snap.backoff_until } else { 0 });
            let note = acc
                .map(|a| a.note.clone())
                .unwrap_or_else(|| if p.id == "default" { snap.note.clone() } else { String::new() });
            AccountView {
                connected: has_credential(&p.id),
                status,
                fetched_at,
                backoff_until,
                note,
                id: p.id,
                name: p.name,
                address: p.address,
                enabled: p.enabled,
            }
        })
        .collect();
    let auth = auth_state();
    if let Some(id) = auth.profile_id.filter(|id| auth.busy && !views.iter().any(|v| &v.id == id)) {
        views.push(AccountView {
            name: display_name(&id, None),
            id,
            address: None,
            enabled: true,
            connected: false,
            status: "needsAuth".into(),
            fetched_at: 0,
            backoff_until: 0,
            note: String::new(),
        });
    }
    views
}

/// `taken` says whether a sign-in is already stored under an id the config no longer lists.
fn next_id(cfg: &Config, taken: impl Fn(&str) -> bool) -> String {
    (2u32..)
        .map(|n| n.to_string())
        .find(|id| !cfg.antigravity_profiles.iter().any(|p| &p.id == id) && !taken(id))
        .unwrap_or_default()
}

#[cfg(windows)]
const LOGIN_SCRIPT: &str = "$Host.UI.RawUI.WindowTitle = 'Codenotch - Antigravity sign-in'; Write-Host 'Complete sign-in in your browser.'; & $env:CODENOTCH_AGY_CLI login; $loginResult = $LASTEXITCODE; if ($loginResult -eq 0) { Write-Host 'Sign-in complete. Codenotch will refresh automatically.'; Start-Sleep -Seconds 2 } else { Write-Host 'Sign-in failed or cancelled. Retry from Codenotch.'; Start-Sleep -Seconds 8 }; exit $loginResult";

#[cfg(windows)]
fn login_command(cli: &Path) -> Result<Command, String> {
    use std::os::windows::process::CommandExt;
    let root = std::env::var_os("SystemRoot").ok_or("Windows directory unavailable.")?;
    let mut cmd = Command::new(std::path::PathBuf::from(root).join("System32/WindowsPowerShell/v1.0/powershell.exe"));
    cmd.args(["-NoLogo", "-NoProfile", "-Command", LOGIN_SCRIPT])
        .env("CODENOTCH_AGY_CLI", cli)
        .env("AGY_CLI_DISABLE_AUTO_UPDATE", "true");
    cmd.current_dir(dirs::home_dir().ok_or("Home directory unavailable.")?);
    cmd.creation_flags(0x0000_0010);
    Ok(cmd)
}

#[cfg(not(windows))]
fn login_command(_cli: &Path) -> Result<Command, String> {
    Err("Antigravity multi-account sign-in requires Windows".into())
}

fn terminate(child: &mut Child) {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        use std::process::Stdio;
        if let Some(root) = std::env::var_os("SystemRoot") {
            let _ = Command::new(std::path::PathBuf::from(root).join("System32/taskkill.exe"))
                .args(["/PID", &child.id().to_string(), "/T", "/F"])
                .creation_flags(0x0800_0000)
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
        }
    }
    let _ = child.kill();
    let _ = child.wait();
}

fn wait_child(child: &mut Child, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return status.success(),
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(250)),
            _ => {
                terminate(child);
                return false;
            }
        }
    }
}

fn start_login_flow(app: AppHandle, profile_id: String, is_new: bool, timeout: Duration) -> Result<(), String> {
    let cli = crate::agy_cli::find_agy()
        .or_else(crate::agy_cli::bundled_agy)
        .ok_or("Antigravity CLI not found. Install agy first.")?;
    let guard = try_acquire_auth().ok_or("Antigravity sign-in is already running.")?;
    let mut cmd = login_command(&cli)?;
    let original_live = if profile_id != "default" {
        let _lock = CREDENTIAL_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        read_target_blob(LIVE_TARGET)
    } else {
        None
    };
    let mut child = cmd.spawn().map_err(|_| "Unable to open Antigravity sign-in window.")?;
    *AUTH_PROFILE_ID.lock().unwrap_or_else(|e| e.into_inner()) = Some(profile_id.clone());
    *auth_message() = "Complete sign-in in the browser or terminal window.".into();
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    AUTH_DEADLINE.store((now + timeout).as_millis() as u64, Ordering::Release);

    std::thread::spawn(move || {
        let ok = wait_child(&mut child, timeout);
        let mut captured = false;
        if ok {
            let _lock = CREDENTIAL_LOCK.lock().unwrap_or_else(|e| e.into_inner());
            let email = crate::agy_cli::read_login_email_with(&cli);
            if profile_id == "default" {
                captured = read_target_blob(LIVE_TARGET).is_some() || read_target_blob(LEGACY_TARGET).is_some();
                if let Some(addr) = email {
                    update_profile_address(&app, "default", &addr);
                }
            } else {
                let restore = LiveCredentialRestore { original: original_live };
                if let Some(new_blob) = read_target_blob(LIVE_TARGET) {
                    if write_target_blob(&vault_target(&profile_id), &profile_id, &new_blob).is_ok() {
                        captured = true;
                        let st = app.state::<AppState>();
                        let mut cfg = st.cfg.lock().unwrap();
                        if let Some(p) = cfg.antigravity_profiles.iter_mut().find(|p| p.id == profile_id) {
                            if email.is_some() {
                                p.address = email;
                            }
                            p.enabled = true;
                        } else {
                            cfg.antigravity_profiles.push(AntigravityProfileConfig {
                                id: profile_id.clone(),
                                name: display_name(&profile_id, email.as_deref()),
                                address: email,
                                enabled: true,
                            });
                        }
                        let next = cfg.clone();
                        drop(cfg);
                        let _ = crate::config::save_checked(&next);
                    }
                }
                drop(restore);
            }
        } else if profile_id != "default" {
            let _lock = CREDENTIAL_LOCK.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(blob) = original_live {
                let _ = write_target_blob(LIVE_TARGET, "antigravity-unified", &blob);
            }
            if is_new {
                delete_target_blob(&vault_target(&profile_id));
            }
        }

        *auth_message() = if ok && captured {
            "Sign-in complete. Refreshing usage...".into()
        } else {
            "Sign-in cancelled, failed or timed out. Try again.".into()
        };
        AUTH_DEADLINE.store(0, Ordering::Release);
        drop(guard);
        changed(&app);
    });
    Ok(())
}

#[tauri::command]
pub fn add_antigravity_account(app: AppHandle) -> Result<String, String> {
    let id = {
        let st = app.state::<AppState>();
        let cfg = st.cfg.lock().unwrap();
        next_id(&cfg, has_credential)
    };
    if id.is_empty() {
        return Err("Unable to allocate Antigravity account id".into());
    }
    start_login_flow(app.clone(), id.clone(), true, NEW_ACCOUNT_SIGN_IN)?;
    changed(&app);
    Ok(id)
}

#[tauri::command]
pub fn connect_antigravity_account(app: AppHandle, id: String) -> Result<(), String> {
    let exists = {
        let st = app.state::<AppState>();
        let cfg = st.cfg.lock().unwrap();
        profiles(&cfg).iter().any(|p| p.id == id)
    };
    if !exists {
        return Err("Unknown Antigravity account".into());
    }
    start_login_flow(app, id, false, LOGIN_TIMEOUT)
}

#[tauri::command]
pub fn set_antigravity_account_enabled(app: AppHandle, id: String, enabled: bool) -> Result<(), String> {
    let st = app.state::<AppState>();
    let mut cfg = st.cfg.lock().unwrap();
    let profile = profiles(&cfg)
        .into_iter()
        .find(|p| p.id == id)
        .ok_or("Unknown Antigravity account")?;
    let mut next = cfg.clone();
    if let Some(p) = next.antigravity_profiles.iter_mut().find(|p| p.id == id) {
        p.enabled = enabled;
    } else {
        next.antigravity_profiles.push(AntigravityProfileConfig {
            id,
            name: profile.name,
            address: profile.address,
            enabled,
        });
    }
    crate::config::save_checked(&next)?;
    *cfg = next;
    drop(cfg);
    changed(&app);
    Ok(())
}

#[tauri::command]
pub fn remove_antigravity_account(app: AppHandle, id: String) -> Result<(), String> {
    if id == "default" {
        return Err("Cannot remove default Antigravity account".into());
    }
    let st = app.state::<AppState>();
    let mut cfg = st.cfg.lock().unwrap();
    let mut next = cfg.clone();
    next.antigravity_profiles.retain(|p| p.id != id);
    crate::config::save_checked(&next)?;
    *cfg = next;
    drop(cfg);
    let _lock = CREDENTIAL_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    delete_target_blob(&vault_target(&id));
    drop(_lock);
    changed(&app);
    Ok(())
}

fn changed(app: &AppHandle) {
    crate::antigravity::request_force_refresh();
    let _ = app.emit("antigravity_accounts_changed", ());
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn antigravity_account_display_names() {
        let named = |accounts: &[(&str, Option<&str>)]| {
            display_names(
                &accounts
                    .iter()
                    .map(|(id, address)| (id.to_string(), address.map(Into::into)))
                    .collect::<Vec<_>>(),
            )
        };
        assert_eq!(named(&[("default", Some("me@gmail.com"))]), ["Antigravity"]);
        assert_eq!(
            named(&[("default", Some("me@gmail.com")), ("2", Some("me@acme.com"))]),
            ["Antigravity Gmail", "Antigravity Acme"]
        );
        assert_eq!(
            named(&[("default", Some("a@gmail.com")), ("2", Some("b@gmail.com"))]),
            ["Antigravity a@gmail.com", "Antigravity b@gmail.com"]
        );
        assert_eq!(
            named(&[("default", None), ("2", None)]),
            ["Antigravity", "Antigravity (2)"]
        );
    }

    #[test]
    fn antigravity_next_id_skips_configured() {
        let mut cfg = Config::default();
        assert_eq!(next_id(&cfg, |_| false), "2");
        assert_eq!(next_id(&cfg, |id| id == "2"), "3", "a stored sign-in is never overwritten");
        cfg.antigravity_profiles.push(AntigravityProfileConfig {
            id: "2".into(),
            name: String::new(),
            address: None,
            enabled: true,
        });
        assert_eq!(next_id(&cfg, |_| false), "3");
    }
}
