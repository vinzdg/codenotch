//! One browser sign-in at a time. Codex keeps the OAuth exchange and the credentials:
//! Codenotch only opens the sign-in page Codex's app-server hands it, adding
//! `prompt=login` so OpenAI asks for the account instead of reusing the browser's
//! ChatGPT session. Without it, adding or replacing a profile silently signs in
//! whichever account the browser holds, usually the one already in ~/.codex.
//! An older Codex without app-server sign-in falls back to `codex login`.
use super::profiles;
use crate::{lock_or_recover, AppState};
use serde::Serialize;
use serde_json::{json, Value};
use std::{
    fs,
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    process::{Child, ChildStdin, Command, Stdio},
    sync::{mpsc, Mutex},
    time::{Duration, Instant, SystemTime},
};
use tauri::{AppHandle, Manager};

/// How long the browser sign-in may take.
const TIMEOUT: Duration = Duration::from_secs(5 * 60);
/// The app-server's start-up and the request that returns the sign-in page.
const HANDSHAKE: Duration = Duration::from_secs(60);
const TICK: Duration = Duration::from_millis(250);
/// Codex writes auth.json before it reports success; allow a slow disk a moment.
const SAVED: Duration = Duration::from_secs(3);

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
enum Status { Idle, Waiting, Complete, Failed, Cancelled, TimedOut, SaveFailed }

#[derive(Clone, Serialize)]
pub struct AuthState {
    profile_id: String,
    status: Status,
    /// The sign-in page reached the browser. Until then Settings says it is opening it,
    /// as starting Codex can take a few seconds.
    opened: bool,
    #[serde(skip)]
    cancel: bool,
    // Only the last unfinished creation can be retried. Never accept a path
    // from Settings or reuse an arbitrary existing folder on a duplicate.
    #[serde(skip)]
    pending_dir: Option<PathBuf>,
}

static AUTH: Mutex<AuthState> = Mutex::new(AuthState {
    profile_id: String::new(), status: Status::Idle, opened: false, cancel: false, pending_dir: None,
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

fn cancel_requested() -> bool {
    lock_or_recover(&AUTH).cancel
}

fn page_opened() {
    let mut auth = lock_or_recover(&AUTH);
    if auth.status == Status::Waiting { auth.opened = true; }
}

/// Fixed arguments in the profile's own home, file-backed credentials Codenotch can
/// read, and no API key that would let Codex skip the browser.
fn codex_command(cli: &Path, dir: &Path, subcommand: &str) -> Command {
    let mut cmd = Command::new(cli);
    cmd.args([subcommand, "-c", "cli_auth_credentials_store=file"])
        .env("CODEX_HOME", dir)
        .env_remove("OPENAI_API_KEY").env_remove("CODEX_API_KEY")
        .stderr(Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    cmd
}

fn login_command(cli: &Path, dir: &Path) -> Command {
    let mut cmd = codex_command(cli, dir, "login");
    cmd.stdin(Stdio::null()).stdout(Stdio::null());
    cmd
}

fn app_server_command(cli: &Path, dir: &Path) -> Command {
    let mut cmd = codex_command(cli, dir, "app-server");
    cmd.stdin(Stdio::piped()).stdout(Stdio::piped());
    cmd
}

/// Codex's sign-in page, made to ask which account to use. Only an https page on an
/// OpenAI host is opened: given a path or another scheme, the shell would run it.
fn sign_in_page(url: &str) -> Option<String> {
    let rest = url.strip_prefix("https://")?;
    let host = &rest[..rest.find(['/', '?', '#']).unwrap_or(rest.len())];
    let openai = host == "auth.openai.com" || host.ends_with(".openai.com");
    let plain_host = host.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-');
    if !openai || !plain_host || url.len() > 8192 || !url.bytes().all(|b| b.is_ascii_graphic())
        || url.contains(['"', '\\', '<', '>']) {
        return None;
    }
    let (page, fragment) = url.split_once('#').map_or((url, None), |(page, f)| (page, Some(f)));
    let (path, query) = page.split_once('?').unwrap_or((page, ""));
    let mut params = query.split('&')
        .filter(|p| !p.is_empty() && *p != "prompt" && !p.starts_with("prompt="))
        .collect::<Vec<_>>();
    params.push("prompt=login");
    let mut out = format!("{path}?{}", params.join("&"));
    if let Some(fragment) = fragment {
        out.push('#');
        out.push_str(fragment);
    }
    Some(out)
}

/// The user's default browser. Not `cmd /C start`, which would end the command at
/// the page's first `&`.
#[cfg(windows)]
fn open_page(url: &str) -> bool {
    use windows::core::{w, HSTRING};
    use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE};
    use windows::Win32::UI::{Shell::ShellExecuteW, WindowsAndMessaging::SW_SHOWNORMAL};
    // The browser's URL handler can be a COM object.
    let com = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE) }.is_ok();
    let opened = unsafe { ShellExecuteW(None, w!("open"), &HSTRING::from(url), None, None, SW_SHOWNORMAL) };
    if com { unsafe { CoUninitialize() } }
    opened.0 as isize > 32
}

#[cfg(not(windows))]
fn open_page(url: &str) -> bool {
    let child = Command::new("xdg-open").arg(url)
        .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null())
        .spawn();
    child.map(|mut c| { std::thread::spawn(move || c.wait()); }).is_ok()
}

enum Wait { Message(Value), Cancelled, TimedOut, Closed }

/// The JSON-RPC conversation with one `codex app-server`, ended by killing it.
struct AppServer {
    child: Child,
    input: ChildStdin,
    lines: mpsc::Receiver<String>,
}

impl AppServer {
    fn start(mut cmd: Command) -> Option<Self> {
        let mut child = cmd.spawn().ok()?;
        let (Some(input), Some(output)) = (child.stdin.take(), child.stdout.take()) else {
            crate::claude_auth::terminate(&mut child);
            return None;
        };
        let (tx, lines) = mpsc::sync_channel(64);
        std::thread::spawn(move || {
            for line in BufReader::new(output).lines().map_while(Result::ok) {
                if tx.send(line).is_err() { break; }
            }
        });
        Some(Self { child, input, lines })
    }

    fn send(&mut self, message: &Value) -> bool {
        writeln!(self.input, "{message}").and_then(|()| self.input.flush()).is_ok()
    }

    fn next(&self, deadline: Instant, cancelled: &dyn Fn() -> bool) -> Wait {
        loop {
            if cancelled() { return Wait::Cancelled; }
            let Some(left) = deadline.checked_duration_since(Instant::now()) else { return Wait::TimedOut };
            match self.lines.recv_timeout(left.min(TICK)) {
                Ok(line) => if let Ok(message) = serde_json::from_str(&line) { return Wait::Message(message) },
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => return Wait::Closed,
            }
        }
    }

    /// A request's result. None when the server refused it, stopped or never answered;
    /// Err only for a cancel.
    fn call(&mut self, id: u64, method: &str, params: Value, deadline: Instant, cancelled: &dyn Fn() -> bool)
        -> Result<Option<Value>, Status> {
        if !self.send(&json!({ "id": id, "method": method, "params": params })) { return Ok(None); }
        loop {
            match self.next(deadline, cancelled) {
                // A request from the server can reuse the id; a reply has no method.
                Wait::Message(m) if m.get("method").is_none() && m.get("id").and_then(Value::as_u64) == Some(id) => {
                    return Ok(m.get("result").filter(|r| r.is_object()).cloned());
                }
                Wait::Message(_) => {}
                Wait::Cancelled => return Err(Status::Cancelled),
                Wait::TimedOut | Wait::Closed => return Ok(None),
            }
        }
    }
}

impl Drop for AppServer {
    fn drop(&mut self) { crate::claude_auth::terminate(&mut self.child); }
}

/// The sign-in through the app-server: Codex starts it and returns the page, Codenotch
/// opens the page, Codex completes it and saves the login. None when this Codex
/// cannot do that, so that `codex login` can.
fn app_server_sign_in(cmd: Command, open: impl FnOnce(&str) -> bool, cancelled: &dyn Fn() -> bool) -> Option<Status> {
    let mut server = AppServer::start(cmd)?;
    let ready = Instant::now() + HANDSHAKE;
    let client = json!({ "clientInfo": { "name": "codenotch", "version": env!("CARGO_PKG_VERSION") } });
    match server.call(1, "initialize", client, ready, cancelled) {
        Ok(Some(_)) => {}
        Ok(None) => return None,
        Err(status) => return Some(status),
    }
    if !server.send(&json!({ "method": "initialized", "params": {} })) { return None; }
    let started = match server.call(2, "account/login/start", json!({ "type": "chatgpt" }), ready, cancelled) {
        Ok(Some(result)) => result,
        Ok(None) => return None,
        Err(status) => return Some(status),
    };
    let login_id = started.get("loginId").and_then(Value::as_str)?.to_owned();
    let page = started.get("authUrl").and_then(Value::as_str).and_then(sign_in_page)?;
    if !open(&page) { return Some(Status::Failed); }
    let deadline = Instant::now() + TIMEOUT;
    loop {
        let message = match server.next(deadline, cancelled) {
            Wait::Message(message) => message,
            Wait::Cancelled => return Some(Status::Cancelled),
            Wait::TimedOut => return Some(Status::TimedOut),
            Wait::Closed => return Some(Status::Failed),
        };
        if message.get("method").and_then(Value::as_str) != Some("account/login/completed") { continue; }
        let params = message.get("params").unwrap_or(&Value::Null);
        if params.get("loginId").and_then(Value::as_str).is_some_and(|id| id != login_id) { continue; }
        let success = params.get("success").and_then(Value::as_bool) == Some(true);
        return Some(if success { Status::Complete } else { Status::Failed });
    }
}

// An old auth.json is normal for reauthentication and cannot signal success.
fn stamp(dir: &Path) -> Option<(SystemTime, u64)> {
    let meta = fs::metadata(profiles::auth_file(dir)?).ok()?;
    Some((meta.modified().ok()?, meta.len()))
}

fn saved(dir: &Path, before: Option<(SystemTime, u64)>) -> bool {
    let until = Instant::now() + SAVED;
    loop {
        let after = stamp(dir);
        if after != before && after.is_some_and(|(_, size)| size > 0) { return true; }
        if Instant::now() >= until { return false; }
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn wait_for_login(child: &mut Child) -> Status {
    let deadline = Instant::now() + TIMEOUT;
    let outcome = loop {
        if cancel_requested() { break Status::Cancelled; }
        match child.try_wait() {
            Ok(Some(exit)) => return if exit.success() { Status::Complete } else { Status::Failed },
            Ok(None) if Instant::now() < deadline => std::thread::sleep(TICK),
            Ok(None) => break Status::TimedOut,
            Err(_) => break Status::Failed,
        }
    };
    // The npm .cmd shim may own both a Node process and the native CLI.
    crate::claude_auth::terminate(child);
    outcome
}

fn sign_in(cli: &Path, dir: &Path, home: &Path) -> Status {
    let mut server = app_server_command(cli, dir);
    server.current_dir(home);
    let open = |url: &str| {
        let opened = open_page(url);
        if opened { page_opened(); }
        opened
    };
    if let Some(status) = app_server_sign_in(server, open, &cancel_requested) { return status; }
    if cancel_requested() { return Status::Cancelled; }
    match login_command(cli, dir).current_dir(home).spawn() {
        // `codex login` opens the page itself as it starts.
        Ok(mut child) => {
            page_opened();
            wait_for_login(&mut child)
        }
        Err(_) => Status::Failed,
    }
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
    // The handshake can take seconds, so it runs on the worker, never on this command.
    *auth = AuthState {
        profile_id: id.clone(), status: Status::Waiting, opened: false, cancel: false,
        pending_dir: adding.then(|| dir.clone()),
    };
    drop(auth);
    std::thread::spawn(move || {
        let mut outcome = sign_in(&cli, &dir, &home);
        if outcome == Status::Complete {
            if !saved(&dir, before) {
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
    fn both_clients_use_only_the_chosen_home_and_fixed_arguments() {
        let cli = Path::new(r"C:\npm tools\codex.cmd");
        let dir = Path::new(r"C:\Users\O'Brien & Co\.codex-work");
        for (cmd, subcommand) in [(login_command(cli, dir), "login"), (app_server_command(cli, dir), "app-server")] {
            assert_eq!(cmd.get_program(), cli.as_os_str());
            assert_eq!(cmd.get_args().collect::<Vec<_>>(), [subcommand, "-c", "cli_auth_credentials_store=file"]);
            assert!(cmd.get_envs().any(|(k, v)| k == "CODEX_HOME" && v == Some(dir.as_os_str())));
            for key in ["OPENAI_API_KEY", "CODEX_API_KEY"] {
                assert!(cmd.get_envs().any(|(k, v)| k == key && v.is_none()), "{key}");
            }
        }
    }

    #[test]
    fn settings_reads_the_profile_the_step_and_whether_the_page_opened_but_no_folder() {
        let state = AuthState {
            profile_id: "codex@2".into(), status: Status::Waiting, opened: true,
            cancel: true, pending_dir: Some(PathBuf::from(r"C:\Users\me\.codex-2")),
        };
        assert_eq!(serde_json::to_value(state).unwrap(),
            json!({ "profile_id": "codex@2", "status": "waiting", "opened": true }));
    }

    const PAGE: &str = "https://auth.openai.com/oauth/authorize?response_type=code&client_id=app_x\
        &redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback&state=abc&originator=codenotch";

    #[test]
    fn the_sign_in_page_asks_for_the_account_and_keeps_everything_else() {
        assert_eq!(sign_in_page(PAGE).unwrap(), format!("{PAGE}&prompt=login"));
        let chosen = "https://auth.openai.com/oauth/authorize?prompt=none&state=abc&prompt#top";
        assert_eq!(sign_in_page(chosen).unwrap(), "https://auth.openai.com/oauth/authorize?state=abc&prompt=login#top");
        assert_eq!(sign_in_page("https://auth.openai.com").unwrap(), "https://auth.openai.com?prompt=login");
    }

    #[test]
    fn only_an_https_page_on_an_openai_host_is_opened() {
        for url in [
            "http://auth.openai.com/oauth/authorize?a=1",
            "file:///C:/Windows/System32/calc.exe",
            r"C:\Windows\System32\calc.exe",
            "calc.exe",
            "https://auth.openai.com.example.net/oauth/authorize",
            "https://auth.openai.com@example.net/oauth/authorize",
            r"https://example.net\.openai.com/oauth/authorize",
            "https://openai.com.evil/",
            "https://notopenai.com/",
            "https://AUTH.OPENAI.COM/oauth/authorize",
            "https://auth.openai.com:8443/oauth/authorize",
            "https://auth.openai.com/oauth/authorize?a=1 b",
            "https://auth.openai.com/oauth/authorize?a=\"1\"",
            "",
        ] {
            assert!(sign_in_page(url).is_none(), "{url}");
        }
        assert!(sign_in_page(&format!("https://auth.openai.com/?{}", "a".repeat(9000))).is_none());
    }

    /// A stand-in for `codex app-server`: a shell script that answers each request
    /// line with the canned reply for its method, then prints anything queued after.
    #[cfg(unix)]
    struct Fake(PathBuf);

    #[cfg(unix)]
    impl Fake {
        fn new(script: &str) -> Self {
            use std::sync::atomic::{AtomicU64, Ordering};
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let path = std::env::temp_dir().join(format!("codenotch-app-server-{}-{}.sh",
                std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
            fs::write(&path, script).unwrap();
            Self(path)
        }

        fn run(&self, open: impl FnOnce(&str) -> bool, cancelled: &dyn Fn() -> bool) -> Option<Status> {
            let mut cmd = Command::new("sh");
            cmd.arg(&self.0).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
            app_server_sign_in(cmd, open, cancelled)
        }
    }

    #[cfg(unix)]
    impl Drop for Fake {
        fn drop(&mut self) { let _ = fs::remove_file(&self.0); }
    }

    /// Replies to initialize and account/login/start, each after a line the client must
    /// skip, then runs the shell command `then`.
    #[cfg(unix)]
    fn server(start_reply: &str, then: &str) -> Fake {
        Fake::new(&format!(r#"
while IFS= read -r line; do
  case "$line" in
    *'"initialize"'*) printf '%s\n' '{{"method":"configWarning","params":{{}}}}' '{{"id":1,"result":{{"userAgent":"fake"}}}}' ;;
    *'"account/login/start"'*) printf '%s\n' '{{"id":2,"method":"item/requestApproval","params":{{}}}}' '{start_reply}'; {then} ;;
  esac
done
"#))
    }

    #[cfg(unix)]
    const STARTED: &str = r#"{"id":2,"result":{"type":"chatgpt","loginId":"ours","authUrl":"https://auth.openai.com/oauth/authorize?response_type=code&state=s"}}"#;

    /// A shell command printing the completion notifications for these sign-ins.
    #[cfg(unix)]
    fn completed(logins: &[(&str, bool)]) -> String {
        let lines = logins.iter().map(|(id, success)| format!(
            r#"'{{"method":"account/login/completed","params":{{"loginId":"{id}","success":{success},"error":null}}}}'"#));
        format!("printf '%s\\n' {}", lines.collect::<Vec<_>>().join(" "))
    }

    #[cfg(unix)]
    #[test]
    fn the_app_server_signs_in_after_the_page_opens_with_the_account_choice() {
        let fake = server(STARTED, &completed(&[("older", false), ("ours", true)]));
        let mut opened = None;
        let status = fake.run(|url| { opened = Some(url.to_owned()); true }, &|| false);
        assert_eq!(status, Some(Status::Complete));
        assert_eq!(opened.as_deref(), Some("https://auth.openai.com/oauth/authorize?response_type=code&state=s&prompt=login"));
        let refused = server(STARTED, &completed(&[("ours", false)]));
        assert_eq!(refused.run(|_| true, &|| false), Some(Status::Failed));
        let closed = server(STARTED, "exit 0");
        assert_eq!(closed.run(|_| true, &|| false), Some(Status::Failed));
    }

    #[cfg(unix)]
    #[test]
    fn a_browser_that_cannot_open_or_a_cancel_stops_the_sign_in() {
        let fake = server(STARTED, ":");
        assert_eq!(fake.run(|_| false, &|| false), Some(Status::Failed));
        let pending = Fake::new("while IFS= read -r line; do :; done");
        assert_eq!(pending.run(|_| panic!("no page yet"), &|| true), Some(Status::Cancelled));
        let waiting = server(STARTED, ":");
        let opened = std::cell::Cell::new(false);
        assert_eq!(waiting.run(|_| { opened.set(true); true }, &|| opened.get()), Some(Status::Cancelled));
    }

    #[cfg(unix)]
    #[test]
    fn an_older_codex_or_an_unexpected_page_falls_back_to_codex_login() {
        let unsupported = server(r#"{"id":2,"error":{"code":-32601,"message":"method not found"}}"#, ":");
        assert_eq!(unsupported.run(|_| panic!("opened"), &|| false), None);
        let elsewhere = server(&STARTED.replace("auth.openai.com", "login.example.net"), ":");
        assert_eq!(elsewhere.run(|_| panic!("opened"), &|| false), None);
        let no_server = Fake::new("exit 2");
        assert_eq!(no_server.run(|_| panic!("opened"), &|| false), None);
        let mut missing = Command::new("/nonexistent/codex");
        missing.stdin(Stdio::piped()).stdout(Stdio::piped());
        assert_eq!(app_server_sign_in(missing, |_| panic!("opened"), &|| false), None);
    }

    /// `CODENOTCH_CODEX=<codex executable> cargo test live_app_server -- --ignored`
    #[test]
    #[ignore = "Starts a real Codex app-server sign-in in a scratch home and cancels it; opt in explicitly"]
    fn live_app_server_hands_over_its_sign_in_page() {
        let cli = std::env::var_os("CODENOTCH_CODEX").map(PathBuf::from)
            .or_else(super::super::find_executable).expect("set CODENOTCH_CODEX");
        let home = std::env::temp_dir().join(format!("codenotch-live-login-{}", std::process::id()));
        fs::create_dir_all(&home).unwrap();
        let page = std::cell::RefCell::new(None::<String>);
        let status = app_server_sign_in(app_server_command(&cli, &home),
            |url| { *page.borrow_mut() = Some(url.to_owned()); true }, &|| page.borrow().is_some());
        let leftover = home.join("auth.json").exists();
        let _ = fs::remove_dir_all(&home);
        assert_eq!(status, Some(Status::Cancelled));
        let page = page.into_inner().expect("a sign-in page");
        assert!(page.starts_with("https://auth.openai.com/oauth/authorize?"), "{}", page.split('?').next().unwrap());
        assert!(page.ends_with("&prompt=login") && page.matches("prompt=").count() == 1);
        assert!(!leftover, "a cancelled sign-in saved credentials");
    }
}
