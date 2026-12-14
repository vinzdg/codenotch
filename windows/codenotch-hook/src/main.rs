//! codenotch-hook: the minimal client Claude Code's hooks call.
//! Duty: report the event plus stdin JSON to the main app. It never starts the app: as on the Mac,
//! Codenotch runs when it is opened or at sign-in, and a hook that finds it closed gives up.
//! Iron rule: never block Claude Code — ~2 s total budget, and every failure exits 0 silently.

use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::{Duration, Instant};

const TOTAL_BUDGET: Duration = Duration::from_secs(2);
const IO_TIMEOUT: Duration = Duration::from_millis(150);

const DEFAULT_PORT: u16 = 48666;
const MAX_STDIN: u64 = 256 * 1024;

fn main() {
    let event = std::env::args().nth(1).unwrap_or_else(|| "ping".into());

    // The hook's stdin is the JSON Claude Code provides (session_id / cwd / prompt / message…)
    let mut body = String::new();
    let _ = std::io::stdin().take(MAX_STDIN).read_to_string(&mut body);

    let deadline = Instant::now() + TOTAL_BUDGET;
    let token = read_token();
    let ppid = parent_pid();

    // Not running: give up quietly — never affect Claude Code. Hooks never
    // start the app (#577), so there is nothing to wait for and retry.
    let _ = send(read_port(), &token, &event, ppid, &body, deadline);
}

/// Pulls auth token out of %APPDATA%\codenotch\auth_token (hand-rolled scan, no dependency)
fn read_token() -> String {
    let path = match std::env::var("APPDATA") {
        Ok(a) => format!("{a}\\codenotch\\auth_token"),
        Err(_) => return String::new(),
    };
    std::fs::read_to_string(path)
        .map(|s| s.trim().to_string())
        .unwrap_or_default()
}

/// Pulls "port": N out of %APPDATA%\codenotch\config.json (hand-rolled scan, no dependency)
fn read_port() -> u16 {
    #[cfg(windows)]
    let path = std::env::var_os("APPDATA").map(|dir| std::path::PathBuf::from(dir).join("codenotch/config.json"));
    #[cfg(not(windows))]
    let path = std::env::var_os("XDG_CONFIG_HOME").filter(|dir| !dir.is_empty())
        .map(std::path::PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|dir| std::path::PathBuf::from(dir).join(".config")))
        .map(|dir| dir.join("codenotch/config.json"));
    let Some(path) = path else { return DEFAULT_PORT };
    let Ok(txt) = std::fs::read_to_string(path) else {
        return DEFAULT_PORT;
    };
    port_from_config(&txt).unwrap_or(DEFAULT_PORT)
}

fn port_from_config(txt: &str) -> Option<u16> {
    let after_key = txt.split_once("\"port\"")?.1.trim_start().strip_prefix(':')?.trim_start();
    let end = after_key.find(|c: char| !c.is_ascii_digit()).unwrap_or(after_key.len());
    let rest = after_key[end..].trim_start();
    if !rest.starts_with([',', '}']) {
        return None;
    }
    after_key[..end].parse::<u16>().ok().filter(|port| *port != 0)
}

fn timeout(deadline: Instant) -> std::io::Result<Duration> {
    let left = deadline.saturating_duration_since(Instant::now());
    if left.is_zero() {
        return Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "hook deadline reached"));
    }
    Ok(left.min(IO_TIMEOUT))
}

fn build_request(event: &str, ppid: u32, token: &str, body: &str) -> String {
    let auth_header = if !token.is_empty() {
        format!("X-Codenotch-Token: {}\r\n", token)
    } else {
        String::new()
    };
    format!(
        "POST /event?e={}&ppid={} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\n{}Connection: close\r\n\r\n{}",
        event,
        ppid,
        body.len(),
        auth_header,
        body
    )
}

fn send(port: u16, token: &str, event: &str, ppid: u32, body: &str, deadline: Instant) -> std::io::Result<()> {
    let addr = std::net::SocketAddr::from(([127, 0, 0, 1], port));
    let mut s = TcpStream::connect_timeout(&addr, timeout(deadline)?)?;
    s.set_write_timeout(Some(timeout(deadline)?))?;
    let req = build_request(event, ppid, token, body);
    s.write_all(req.as_bytes())?;
    let mut buf = [0u8; 64];
    let mut count = 0;
    while count < buf.len() && !buf[..count].ends_with(b"\r\n") {
        s.set_read_timeout(Some(timeout(deadline)?))?;
        let read = s.read(&mut buf[count..count + 1])?;
        if read == 0 { break; }
        count += read;
    }
    if !buf[..count].starts_with(b"HTTP/1.1 200 ") && !buf[..count].starts_with(b"HTTP/1.0 200 ") {
        return Err(std::io::Error::other("event server did not acknowledge the event"));
    }
    Ok(())
}

/// Parent process PID (≈ the Claude Code CLI process) via NtQueryInformationProcess, no dependency
#[cfg(windows)]
fn parent_pid() -> u32 {
    #[repr(C)]
    struct Pbi {
        exit_status: isize,
        peb: usize,
        affinity_mask: usize,
        base_priority: isize,
        unique_process_id: usize,
        inherited_from_unique_process_id: usize,
    }
    extern "system" {
        fn NtQueryInformationProcess(
            handle: isize,
            class: u32,
            info: *mut Pbi,
            len: u32,
            ret_len: *mut u32,
        ) -> i32;
    }
    unsafe {
        let mut pbi = std::mem::zeroed::<Pbi>();
        let mut ret = 0u32;
        // -1 = GetCurrentProcess()
        if NtQueryInformationProcess(
            -1,
            0,
            &mut pbi,
            std::mem::size_of::<Pbi>() as u32,
            &mut ret,
        ) == 0
        {
            return pbi.inherited_from_unique_process_id as u32;
        }
    }
    0
}

#[cfg(not(windows))]
fn parent_pid() -> u32 {
    std::os::unix::process::parent_id()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_build_request_with_token() {
        let req = build_request("session_start", 1234, "secret123", "{}");
        assert!(req.contains("POST /event?e=session_start&ppid=1234 HTTP/1.1\r\n"));
        assert!(req.contains("X-Codenotch-Token: secret123\r\n"));
        assert!(req.contains("Content-Length: 2\r\n"));
    }

    #[test]
    fn test_build_request_without_token() {
        let req = build_request("running", 5678, "", "{}");
        assert!(req.contains("POST /event?e=running&ppid=5678 HTTP/1.1\r\n"));
        assert!(!req.contains("X-Codenotch-Token"));
    }

    use std::net::TcpListener;

    #[test]
    fn port_parser_accepts_persisted_json_and_rejects_invalid_values() {
        assert_eq!(port_from_config("\u{feff}{\"port\": 39666, \"scale\": 1}"), Some(39666));
        for json in [r#"{"port":null,"scale":123}"#, r#"{"port":-1}"#, r#"{"port":65536}"#, r#"{"port":0}"#, r#"{"port":12.5}"#, ""] {
            assert_eq!(port_from_config(json), None, "{json}");
        }
    }

    #[test]
    fn expired_deadline_prevents_connecting() {
        assert_eq!(send(1, "", "ping", 0, "{}", Instant::now()).unwrap_err().kind(), std::io::ErrorKind::TimedOut);
    }

    #[test]
    fn unresponsive_listener_cannot_hold_the_hook_past_its_deadline() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let started = Instant::now();
        assert!(send(port, "", "running", 0, "{}", started + Duration::from_millis(100)).is_err());
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    #[test]
    fn server_must_acknowledge_delivery() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let peer = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
            let mut bytes = [0; 4096];
            let _ = stream.read(&mut bytes).unwrap();
            stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok").unwrap();
        });
        assert!(send(port, "", "running", 0, "{}", Instant::now() + TOTAL_BUDGET).is_ok());
        peer.join().unwrap();
    }
}
