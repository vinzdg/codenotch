//! One browser sign-in at a time. Only the CLI handles credentials and URLs.
use super::profiles;
use crate::{lock_or_recover, AppState};
use serde::Serialize;
use std::{
    fs,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::Mutex,
    time::{Duration, Instant, SystemTime},
};
use tauri::{AppHandle, Manager};

const TIMEOUT: Duration = Duration::from_secs(5 * 60);

#[derive(Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
enum Status { Idle, Waiting, Complete, Failed, Cancelled, TimedOut, SaveFailed }

#[derive(Clone, Serialize)]
pub struct AuthState {
    profile_id: String,
    status: Status,
    #[serde(skip)]
    cancel: bool,
    // Only the last unfinished creation can be retried. Never accept a path
    // from Settings or reuse an arbitrary existing folder on a duplicate.
    #[serde(skip)]
    pending_dir: Option<PathBuf>,
}

static AUTH: Mutex<AuthState> = Mutex::new(AuthState {
    profile_id: String::new(), status: Status::Idle, cancel: false, pending_dir: None,
});

#[tauri::command]
pub fn get_codex_auth() -> AuthState {
    lock_or_recover(&AUTH).clone()
}

#[tauri::command]
pub fn cancel_codex_login() {
    let mut auth = lock_or_recover(&AUTH);
    if auth.status == Status::Waiting { auth.cancel = true; }
}

fn login_command(cli: &Path, dir: &Path) -> Command {
    let mut cmd = Command::new(cli);
    cmd.args(["login", "-c", "cli_auth_credentials_store=file"])
        .env("CODEX_HOME", dir)
        .env_remove("OPENAI_API_KEY").env_remove("CODEX_API_KEY")
        .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    cmd
}

// An old auth.json is normal for reauthentication and cannot signal success.
fn stamp(dir: &Path) -> Option<(SystemTime, u64)> {
    let meta = fs::metadata(profiles::auth_file(dir)?).ok()?;
    Some((meta.modified().ok()?, meta.len()))
}

fn wait_for_login(child: &mut Child) -> Status {
    let deadline = Instant::now() + TIMEOUT;
    let outcome = loop {
        if lock_or_recover(&AUTH).cancel { break Status::Cancelled; }
        match child.try_wait() {
            Ok(Some(exit)) => return if exit.success() { Status::Complete } else { Status::Failed },
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(250)),
            Ok(None) => break Status::TimedOut,
            Err(_) => break Status::Failed,
        }
    };
    // The npm .cmd shim may own both a Node process and the native CLI.
    crate::claude_auth::terminate(child);
    outcome
}

enum Request { Add(String), Connect(String) }

fn start(app: AppHandle, request: Request) -> Result<(), &'static str> {
    let mut auth = lock_or_recover(&AUTH);
    if auth.status == Status::Waiting { return Err("busy"); }
    let cli = super::native_codex().or_else(super::find_executable).ok_or("missingCli")?;
    let home = dirs::home_dir().ok_or("unavailable")?;
    let (id, dir, adding) = match request {
        Request::Add(name) => {
            let (id, dir) = profiles::create_profile(&home, &name)?;
            (id, dir, true)
        }
        Request::Connect(id) => {
            let pending = auth.pending_dir.as_ref().filter(|_| auth.profile_id == id);
            if let Some(dir) = pending {
                if profiles::auth_file(dir).is_some() { return Err("unavailable"); }
                (id, dir.clone(), true)
            } else {
                let st = app.state::<AppState>();
                let dir = lock_or_recover(&st.codex).reauth_dir(&id).ok_or("unavailable")?;
                (id, dir, false)
            }
        }
    };
    if !profiles::safe_home(&dir) || !dir.is_dir() { return Err("unavailable"); }
    let before = stamp(&dir);
    *auth = AuthState {
        profile_id: id.clone(), status: Status::Failed, cancel: false,
        pending_dir: adding.then(|| dir.clone()),
    };
    let mut child = login_command(&cli, &dir).current_dir(home).spawn().map_err(|_| "failed")?;
    auth.status = Status::Waiting;
    std::thread::spawn(move || {
        let mut outcome = wait_for_login(&mut child);
        if outcome == Status::Complete {
            let after = stamp(&dir);
            if after == before || !after.is_some_and(|(_, size)| size > 0) {
                outcome = Status::Failed;
            } else if profiles::finish_login(&app, &id, &dir, adding).is_err() {
                outcome = Status::SaveFailed;
            }
        }
        let mut auth = lock_or_recover(&AUTH);
        auth.status = outcome;
        if matches!(outcome, Status::Complete | Status::SaveFailed) { auth.pending_dir = None; }
    });
    Ok(())
}

#[tauri::command]
pub fn add_codex_account(app: AppHandle, name: String) -> Result<(), &'static str> {
    start(app, Request::Add(name))
}

#[tauri::command]
pub fn connect_codex_account(app: AppHandle, id: String) -> Result<(), &'static str> {
    start(app, Request::Connect(id))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn login_uses_only_the_chosen_home_and_fixed_arguments() {
        let cli = Path::new(r"C:\npm tools\codex.cmd");
        let dir = Path::new(r"C:\Users\O'Brien & Co\.codex-work");
        let cmd = login_command(cli, dir);
        assert_eq!(cmd.get_program(), cli.as_os_str());
        assert_eq!(cmd.get_args().collect::<Vec<_>>(), ["login", "-c", "cli_auth_credentials_store=file"]);
        assert!(cmd.get_envs().any(|(k, v)| k == "CODEX_HOME" && v == Some(dir.as_os_str())));
    }
}
