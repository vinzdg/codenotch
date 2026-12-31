//! Antigravity usage adapter.
//!
//! Preferred path: when official Antigravity CLI (`agy.exe`) is installed
//! (`%LOCALAPPDATA%\agy\bin\agy.exe` or `PATH`), executes standalone `agy --print /usage`
//! via native Windows ConPTY inside a bounded JobObject without running the full IDE.
//! Refreshes at startup and explicit/hover requests with a 5-minute TTL cache.
//!
//! Fallback path, when the CLI is absent (as upstream, most honest first):
//!   1. Local bridge: find the IDE's `language_server*` process or, in newer builds and in VS Code's
//!      Antigravity extension, `agy.exe --hub` (its command line carries `--csrf_token <t>` or
//!      `--csrf_token=<t>`; the port is random at runtime, and can only be found in the listening
//!      table; it opens two ports and only one answers this RPC, so both are tried). Newer
//!      servers hide the token from the command line and write
//!      `~/.gemini/antigravity*/daemon/hub_<port>.json` instead (`csrfToken` with `httpsPort`,
//!      or `httpPort` over plain HTTP when 2.43+ leaves `httpsPort` at 0),
//!      POST `https://127.0.0.1:<port>/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary`
//!      with header `x-codeium-csrf-token: <t>` (Antigravity sits on the Codeium stack; the header
//!      name never changed) and body `{"forceRefresh":true}` (otherwise the server answers from
//!      QuotaSummaryCache). Self-signed certificate → verification is relaxed for 127.0.0.1 only.
//!      Reply `{response:{groups:[{displayName, buckets:[{bucketId, displayName, remainingFraction, resetTime}]}]}}`
//!      — it reports what **remains**, so used = 1 - remainingFraction; the label is
//!      group.displayName (buckets only ever say "Weekly Limit Remaining").
//!   2. Antigravity is closed: `~/.gemini/bin/agy.exe`, which the IDE and VS Code's extension install,
//!      reads the quota without them. It is about 200 MB for twelve seconds, so it runs at launch, on
//!      a click and on a hover, at most once per `CLI_TTL`, and never on the poll's timer.
//!      Otherwise, a source that answered before and does not now: keep the last percentage marked
//!      stale rather than switching to a count.
//!   3. Credential path (when a Google token exists): Windows Credential Manager target
//!      `gemini:antigravity` (Go keyring: service:user), value JSON
//!      `{auth_method, token:{access_token, expiry (RFC3339 with offset)}}`; on macOS it carries a
//!      `go-keyring-base64:` prefix, and both forms are accepted. POST `:loadCodeAssist`
//!      (`{"metadata":{"pluginType":"GEMINI"}}`, not ANTIGRAVITY) for the tier name; then try
//!      `:retrieveUserQuotaSummary` (empty body `{}`), which is 200 only for licensed accounts, and
//!      parse it defensively (no positive limit, or used > 1.5×limit → discard).
//!   4. Fallback: count today's `source=="MODEL"` steps in every install's
//!      `~/.gemini/antigravity*/brain/*/.system_generated/logs/transcript.jsonl` (created_at is UTC,
//!      compared by local day). This is a **count, not a percentage** — there is no published
//!      denominator, so the ring draws only its track.
//!
//! Read only; token values are never cached and never appear in any log.

use crate::usage::{LimitWindow, UsageSnapshot, FIVE_HOURS_MS, SEVEN_DAYS_MS};
use crate::AppState;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter, Manager};

const POLL_SECS: u64 = 300;
const CLI_TTL: Duration = Duration::from_secs(300);
const LOAD_CODE_ASSIST: &str = "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist";
const QUOTA_SUMMARY: &str = "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary";
const LS_SERVICE: &str = "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary";
const CSRF_HEADER: &str = "x-codeium-csrf-token";

static REFRESH_CLI: Mutex<Option<std::sync::mpsc::SyncSender<()>>> = Mutex::new(None);
static FORCE_CLI: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static REFRESH_LEGACY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static HOVERED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub fn request_refresh() {
    if let Some(sender) = REFRESH_CLI.lock().unwrap().as_ref() {
        FORCE_CLI.store(true, std::sync::atomic::Ordering::Release);
        let _ = sender.try_send(());
    } else {
        REFRESH_LEGACY.store(true, std::sync::atomic::Ordering::Relaxed);
    }
}

pub fn request_force_refresh() {
    request_refresh();
}

#[cfg(test)]
pub fn request_hover_refresh() {
    if let Some(sender) = REFRESH_CLI.lock().unwrap().as_ref() {
        let _ = sender.try_send(());
    } else {
        HOVERED.store(true, std::sync::atomic::Ordering::Relaxed);
    }
}

#[cfg(test)]
#[test]
fn hover_does_not_request_legacy_refresh() {
    assert!(REFRESH_CLI.lock().unwrap().is_none());
    request_hover_refresh();
    assert!(!REFRESH_LEGACY.load(std::sync::atomic::Ordering::Relaxed));
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Every install's state directory — `antigravity`, `antigravity-ide`, `antigravity-cli`, … — not
/// just the first that exists: switching flavour leaves the old directory behind, so the first can
/// be empty while the transcripts sit in the next (#84 hit this on macOS).
pub(crate) fn state_roots() -> Vec<PathBuf> {
    dirs::home_dir().map(|h| state_roots_in(&h)).unwrap_or_default()
}

fn state_roots_in(home: &Path) -> Vec<PathBuf> {
    let Ok(rd) = std::fs::read_dir(home.join(".gemini")) else { return vec![] };
    let mut out: Vec<PathBuf> = rd
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().starts_with("antigravity"))
        .map(|e| e.path())
        .filter(|p| p.is_dir())
        .collect();
    out.sort();
    out
}

fn store_path() -> PathBuf {
    crate::config::config_path().with_file_name("antigravity.json")
}

pub fn load_persisted() -> UsageSnapshot {
    if crate::agy_cli::find_agy().is_some() {
        let mut snap = std::fs::read_to_string(store_path())
            .ok()
            .and_then(|s| serde_json::from_str::<UsageSnapshot>(&s).ok())
            .unwrap_or_default();
        if !snap.note.starts_with("via Antigravity CLI") {
            snap = UsageSnapshot::default();
        }
        snap.status = if snap.windows.is_empty() {
            "error"
        } else if now_ms().saturating_sub(snap.fetched_at) < CLI_TTL.as_millis() as u64 {
            "ok"
        } else {
            "stale"
        }
        .into();
        if snap.windows.is_empty() {
            snap.note = "Waiting for Antigravity CLI quota".into();
        }
        snap
    } else {
        std::fs::read_to_string(store_path())
            .ok()
            .and_then(|t| serde_json::from_str::<UsageSnapshot>(&t).ok())
            .map(|mut s| {
                if !s.windows.is_empty() {
                    s.status = "stale".into();
                }
                s
            })
            .unwrap_or_default()
    }
}

fn persist(s: &UsageSnapshot) {
    let _ = crate::agy_cli::save_persisted_to(&store_path(), s);
}

/// Is Antigravity installed: the official CLI is available, or any state
/// directory exists, or Credential Manager holds its token
pub fn present() -> bool {
    crate::agy_cli::find_agy().is_some() || legacy_present()
}

/// Every `~/.gemini/antigravity*` install counts, not only the first one found.
fn legacy_present() -> bool {
    !state_roots().is_empty() || read_credential_raw().is_some()
}

// ---------------- 1. Local bridge ----------------

#[derive(Clone, Debug, PartialEq)]
struct Endpoint {
    ports: Vec<u16>,
    csrf: String,
    /// false for the plain-HTTP hub port newer Antigravity builds publish (`httpPort`).
    tls: bool,
}

fn run_hidden(program: &str, args: &[&str]) -> String {
    let mut cmd = std::process::Command::new(program);
    cmd.args(args).stdin(std::process::Stdio::null()).stderr(std::process::Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000);
    }
    cmd.output().map(|o| String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default()
}

/// `language_server` 2.36 no longer puts `--csrf_token` on its command line: it starts with
/// `--read_host_bridge_token_from_stdin` and writes the token, with the port, to
/// `~/.gemini/antigravity*/daemon/hub_<port>.json`. The process table then has nothing to scrape,
/// and the loopback port answers 401 without the header. Read the hub files first; the command
/// line is kept for builds that still carry the flag there.
#[cfg(windows)]
fn discover() -> Option<Endpoint> {
    if let Some(endpoint) = hub_endpoint() {
        return Some(endpoint);
    }
    // PowerShell CIM query: one "pid<TAB>commandline" per line
    let table = run_hidden(
        "powershell",
        &[
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            "Get-CimInstance Win32_Process -Filter \"Name LIKE '%language_server%' OR Name = 'agy.exe'\" | ForEach-Object { \"$($_.ProcessId)`t$($_.CommandLine)\" }",
        ],
    );
    let (pid, csrf) = server_in(&table)?;
    let ports = listening_ports(pid);
    if ports.is_empty() {
        return None;
    }
    Some(Endpoint { ports, csrf, tls: true })
}

/// The newest hub whose HTTPS port is actually in LISTENING, with the token that goes with it.
/// Antigravity leaves one file behind per run, so mtime alone can name a port that is already gone.
#[cfg(windows)]
fn hub_endpoint() -> Option<Endpoint> {
    hub_endpoint_in(&state_roots(), &listening_ports_all())
}

/// Split from the environment for the test: the directories it reads and the ports that answer
/// are both facts about the machine, and neither can be faked by a unit test.
#[cfg(windows)]
fn hub_endpoint_in(roots: &[PathBuf], listening: &[u16]) -> Option<Endpoint> {
    let mut hubs: Vec<(std::time::SystemTime, PathBuf)> = Vec::new();
    for root in roots {
        let Ok(rd) = std::fs::read_dir(root.join("daemon")) else { continue };
        for path in rd.flatten().map(|e| e.path()) {
            let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            if name.starts_with("hub_") && name.ends_with(".json") {
                let at = std::fs::metadata(&path).and_then(|m| m.modified()).unwrap_or(std::time::UNIX_EPOCH);
                hubs.push((at, path));
            }
        }
    }
    hubs.sort_by(|a, b| b.0.cmp(&a.0));
    for (_, path) in hubs {
        let Ok(text) = std::fs::read_to_string(&path) else { continue };
        let Ok(hub) = serde_json::from_str::<serde_json::Value>(&text) else { continue };
        let Some(csrf) = hub.get("csrfToken").and_then(|v| v.as_str()) else { continue };
        let https = hub.get("httpsPort").and_then(|v| v.as_u64()).unwrap_or(0) as u16;
        if https != 0 && listening.contains(&https) {
            return Some(Endpoint { ports: vec![https], csrf: csrf.to_string(), tls: true });
        }
        let http = hub.get("httpPort").and_then(|v| v.as_u64()).unwrap_or(0) as u16;
        if http != 0 && listening.contains(&http) {
            return Some(Endpoint { ports: vec![http], csrf: csrf.to_string(), tls: false });
        }
    }
    None
}

/// Every loopback port in LISTENING, from the same netstat the per-pid lookup reads
#[cfg(windows)]
fn listening_ports_all() -> Vec<u16> {
    let out = run_hidden("netstat", &["-ano", "-p", "TCP"]);
    let mut ports: Vec<u16> = out
        .lines()
        .filter(|l| l.contains("LISTENING"))
        .filter_map(|l| {
            let cols: Vec<&str> = l.split_whitespace().collect();
            if cols.len() < 5 {
                return None;
            }
            let local = cols[1];
            if !local.starts_with("127.0.0.1:") {
                return None;
            }
            local.rsplit(':').next()?.parse::<u16>().ok()
        })
        .collect();
    ports.sort_unstable();
    ports.dedup();
    ports
}

#[cfg(not(windows))]
fn discover() -> Option<Endpoint> {
    let table = run_hidden("ps", &["-Ao", "pid,command"]);
    let line = table.lines().find(|l| l.contains("language_server") && l.contains("--csrf_token"))?;
    let pid: u32 = line.trim().split_whitespace().next()?.parse().ok()?;
    let csrf = flag_value(line, "--csrf_token")?;
    let out = run_hidden("lsof", &["-nP", "-a", "-p", &pid.to_string(), "-iTCP", "-sTCP:LISTEN"]);
    let ports: Vec<u16> = out
        .lines()
        .filter_map(|l| l.split_whitespace().rev().find(|w| w.contains(':')))
        .filter_map(|a| a.rsplit(':').next()?.parse().ok())
        .collect();
    if ports.is_empty() {
        return None;
    }
    Some(Endpoint { ports, csrf, tls: true })
}

/// The IDE's `language_server` first, as on the Mac, then `agy.exe --hub`. Only a server with a
/// token: without one the hub answers 401.
#[cfg_attr(not(windows), allow(dead_code))]
fn server_in(table: &str) -> Option<(u32, String)> {
    let servers: Vec<&str> = table.lines().filter(|l| l.contains("--csrf_token")).collect();
    let line = servers.iter().find(|l| l.contains("language_server")).or(servers.first())?;
    let (pid, cmdline) = line.split_once('\t')?;
    Some((pid.trim().parse().ok()?, flag_value(cmdline, "--csrf_token")?))
}

/// `--flag value` or `--flag=value`, which is how `agy.exe` gets its flags
fn flag_value(line: &str, flag: &str) -> Option<String> {
    let mut parts = line.split_whitespace();
    while let Some(part) = parts.next() {
        let value = if part == flag {
            parts.next()?
        } else if let Some(value) = part.strip_prefix(flag).and_then(|rest| rest.strip_prefix('=')) {
            value
        } else {
            continue;
        };
        return Some(value.trim_matches('"').to_string());
    }
    None
}

/// netstat -ano: `TCP 127.0.0.1:PORT 0.0.0.0:0 LISTENING PID`
#[cfg(windows)]
fn listening_ports(pid: u32) -> Vec<u16> {
    let out = run_hidden("netstat", &["-ano", "-p", "TCP"]);
    let pid_s = pid.to_string();
    let mut ports: Vec<u16> = out
        .lines()
        .filter(|l| l.contains("LISTENING"))
        .filter_map(|l| {
            let cols: Vec<&str> = l.split_whitespace().collect();
            if cols.len() < 5 || cols[4] != pid_s {
                return None;
            }
            cols[1].rsplit(':').next()?.parse::<u16>().ok()
        })
        .collect();
    ports.sort_unstable();
    ports.dedup();
    ports
}

/// Loopback only: the self-signed certificate is accepted for 127.0.0.1 alone (never used for any public request)
fn local_agent() -> Option<ureq::Agent> {
    let tls = native_tls::TlsConnector::builder()
        .danger_accept_invalid_certs(true)
        .danger_accept_invalid_hostnames(true)
        .build()
        .ok()?;
    Some(ureq::AgentBuilder::new().try_proxy_from_env(false).tls_connector(Arc::new(tls)).timeout(Duration::from_secs(10)).build())
}

fn bridge_quota(ep: &Endpoint) -> Result<Vec<LimitWindow>, String> {
    let agent = if ep.tls {
        local_agent().ok_or("TLS setup failed")?
    } else {
        ureq::AgentBuilder::new().try_proxy_from_env(false).timeout(Duration::from_secs(10)).build()
    };
    let scheme = if ep.tls { "https" } else { "http" };
    let mut last = String::from("no port answered");
    for port in &ep.ports {
        let url = format!("{scheme}://127.0.0.1:{port}{LS_SERVICE}");
        match agent
            .post(&url)
            .set("Content-Type", "application/json")
            .set(CSRF_HEADER, &ep.csrf)
            .send_string(r#"{"forceRefresh":true}"#)
        {
            Ok(r) => match r.into_json::<serde_json::Value>() {
                Ok(v) => {
                    let w = windows_from_bridge(&v);
                    if !w.is_empty() {
                        return Ok(w);
                    }
                    last = format!("port {port}: no recognisable groups");
                }
                Err(e) => last = format!("port {port}: {e}"),
            },
            Err(ureq::Error::Status(code, _)) => last = format!("port {port}: HTTP {code}"),
            Err(e) => last = format!("port {port}: {e}"),
        }
    }
    Err(last)
}

fn parse_iso(v: Option<&serde_json::Value>) -> Option<u64> {
    v.and_then(|x| x.as_str())
        .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
        .map(|d| d.timestamp_millis())
        .filter(|&ms| ms > 0)
        .map(|ms| ms as u64)
}

/// The server reports what remains and the notch shows what is used: flip it here so the view never learns about provider differences
pub fn windows_from_bridge(v: &serde_json::Value) -> Vec<LimitWindow> {
    let mut out = Vec::new();
    let Some(groups) = v.pointer("/response/groups").and_then(|g| g.as_array()) else { return out };
    for g in groups {
        let gname = g.get("displayName").and_then(|x| x.as_str());
        let is_carbon_group = gname.is_some_and(|n| n.to_lowercase().contains("carbon"));
        let Some(buckets) = g.get("buckets").and_then(|b| b.as_array()) else { continue };
        for b in buckets {
            let Some(rem) = b.get("remainingFraction").and_then(|x| x.as_f64()) else { continue };
            if !(0.0..=1.0).contains(&rem) {
                continue;
            }
            let bname = b.get("displayName").and_then(|x| x.as_str());
            let raw_id = b.get("bucketId").and_then(|x| x.as_str()).or(gname).unwrap_or("quota");
            let is_carbon = is_carbon_group
                || raw_id.to_lowercase().contains("carbon")
                || bname.is_some_and(|n| n.to_lowercase().contains("carbon"));
            let id = if is_carbon {
                "Claude and GPT models Carbon Weekly Limit".to_string()
            } else {
                raw_id.to_string()
            };
            let label = if is_carbon {
                "Carbon".to_string()
            } else {
                lane_name(&id).or(gname).or(bname).unwrap_or("Usage").to_string()
            };
            let group = if is_carbon {
                Some("Claude and GPT models".to_string())
            } else {
                gname.map(String::from)
            };
            out.push(LimitWindow {
                label,
                group,
                duration_ms: quota_duration_ms(b).or(if is_carbon { Some(SEVEN_DAYS_MS) } else { None }),
                id,
                used: (1.0 - rem).clamp(0.0, 1.0),
                resets_at: parse_iso(b.get("resetTime")),
                ..Default::default()
            });
        }
    }
    order_lanes(&mut out);
    out
}

/// "5-hour Limit" or "Weekly Limit", as the Mac card names Antigravity's lanes, from the language
/// server's `gemini-5h` ids or the CLI's "Gemini Models Five Hour Limit" ones
pub(crate) fn lane_name(id: &str) -> Option<&'static str> {
    let id = id.to_lowercase();
    if id.contains("weekly") {
        Some("Weekly Limit")
    } else if ["5h", "five hour", "hourly"].iter().any(|k| id.contains(k)) {
        Some("5-hour Limit")
    } else {
        None
    }
}

/// Only recognized cadences carry a length; model names alone are not evidence.
pub(crate) fn lane_duration_ms(raw: &str) -> Option<u64> {
    let normalized = raw.trim().to_lowercase().replace('_', "-");
    let value = normalized.strip_suffix(" remaining").unwrap_or(&normalized);
    let value = value.strip_suffix(" limit").unwrap_or(value);
    if value == "weekly" || value.ends_with("-weekly") || value.ends_with(" weekly") {
        Some(SEVEN_DAYS_MS)
    } else if ["session", "5h", "5-hour", "five hour", "five-hour", "hourly"]
        .iter().any(|cadence| value == *cadence || value.strip_suffix(*cadence)
            .is_some_and(|prefix| prefix.ends_with(['-', ' ']))) {
        Some(FIVE_HOURS_MS)
    } else {
        None
    }
}

fn quota_duration_ms(bucket: &serde_json::Value) -> Option<u64> {
    let durations = ["window", "bucketId", "displayName"].map(|key| {
        bucket.get(key).and_then(|v| v.as_str()).and_then(lane_duration_ms)
    });
    if durations.contains(&Some(SEVEN_DAYS_MS)) {
        Some(SEVEN_DAYS_MS)
    } else {
        durations.into_iter().flatten().next()
    }
}

/// The Mac card's order: groups as the source lists them, and in each the 5-hour lane before the
/// weekly one. The language server and the CLI both send weekly first.
pub(crate) fn order_lanes(windows: &mut [LimitWindow]) {
    let mut groups: Vec<Option<String>> = Vec::new();
    for w in windows.iter() {
        if !groups.contains(&w.group) {
            groups.push(w.group.clone());
        }
    }
    let rank = |w: &LimitWindow| {
        if w.id.to_lowercase().contains("carbon") || w.label.to_lowercase().contains("carbon") {
            2
        } else {
            match lane_name(&w.id) {
                Some("5-hour Limit") => 0,
                Some(_) => 1,
                None => 3,
            }
        }
    };
    windows.sort_by_key(|w| (groups.iter().position(|g| *g == w.group), rank(w)));
}

// ---------------- 3. Credential path ----------------

struct Creds {
    access_token: String,
    expired: bool,
    auth_method: String,
}

#[cfg(windows)]
fn read_credential_raw() -> Option<Vec<u8>> {
    crate::antigravity_accounts::read_target_blob(crate::antigravity_accounts::LIVE_TARGET)
        .or_else(|| crate::antigravity_accounts::read_target_blob(crate::antigravity_accounts::LEGACY_TARGET))
}
#[cfg(not(windows))]
fn read_credential_raw() -> Option<Vec<u8>> {
    None
}

/// Raw JSON, or base64 with a `go-keyring-base64:` prefix (UTF-16 storage is accepted too)
fn decode_credential(raw: &[u8]) -> Option<Creds> {
    let mut text = String::from_utf8(raw.to_vec()).unwrap_or_else(|_| {
        // Some writers store the blob as UTF-16LE
        let u16s: Vec<u16> = raw.as_chunks::<2>().0.iter().map(|c| u16::from_le_bytes(*c)).collect();
        String::from_utf16_lossy(&u16s)
    });
    text = text.trim_matches('\0').trim().to_string();
    if let Some(rest) = text.strip_prefix("go-keyring-base64:") {
        let bytes = b64_decode(rest.trim())?;
        text = String::from_utf8(bytes).ok()?;
    }
    let v: serde_json::Value = serde_json::from_str(&text).ok()?;
    let access = v.pointer("/token/access_token")?.as_str()?.to_string();
    let expiry = v.pointer("/token/expiry").and_then(|x| x.as_str()).unwrap_or("");
    let expired = chrono::DateTime::parse_from_rfc3339(expiry)
        .map(|d| (d.timestamp_millis().max(0) as u64) <= now_ms())
        .unwrap_or(false);
    let auth_method = v.get("auth_method").and_then(|x| x.as_str()).unwrap_or("").to_string();
    Some(Creds { access_token: access, expired, auth_method })
}

/// Dependency-free base64 (standard alphabet, tolerant of URL-safe characters and missing padding)
pub(crate) fn b64_decode(s: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(s.len() * 3 / 4);
    let mut buf = 0u32;
    let mut bits = 0u8;
    for c in s.bytes() {
        let sextet: u8 = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' | b'-' => 62,
            b'/' | b'_' => 63,
            b'=' | b'\n' | b'\r' | b' ' => continue,
            _ => return None,
        };
        let v = sextet as u32;
        buf = (buf << 6) | v;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((buf >> bits) & 0xFF) as u8);
        }
    }
    Some(out)
}

fn read_credentials() -> Option<Creds> {
    decode_credential(&read_credential_raw()?)
}

/// Tier name ("Personal"/"Pro"…); 401/403 → NeedsAuth
fn load_tier(token: &str) -> Result<String, String> {
    let agent = ureq::AgentBuilder::new().timeout(Duration::from_secs(15)).build();
    match agent
        .post(LOAD_CODE_ASSIST)
        .set("Authorization", &format!("Bearer {token}"))
        .set("Content-Type", "application/json")
        .send_string(r#"{"metadata":{"pluginType":"GEMINI"}}"#)
    {
        Ok(r) => {
            let v: serde_json::Value = r.into_json().map_err(|e| e.to_string())?;
            let tier = v
                .get("currentTier")
                .or_else(|| {
                    v.get("allowedTiers").and_then(|a| a.as_array()).and_then(|a| {
                        a.iter().find(|t| t.get("isDefault").and_then(|x| x.as_bool()) == Some(true)).or(a.first())
                    })
                })
                .and_then(|t| t.get("name"))
                .and_then(|x| x.as_str())
                .unwrap_or("Gemini");
            Ok(tier.to_string())
        }
        Err(ureq::Error::Status(401, _)) | Err(ureq::Error::Status(403, _)) => Err("needsAuth".into()),
        Err(ureq::Error::Status(code, _)) => Err(format!("HTTP {code}")),
        Err(e) => Err(e.to_string()),
    }
}

/// Direct quota for licensed accounts; a personal account gets 403 → None (not an error)
fn direct_quota(token: &str) -> Option<Vec<LimitWindow>> {
    let agent = ureq::AgentBuilder::new().timeout(Duration::from_secs(15)).build();
    let r = agent
        .post(QUOTA_SUMMARY)
        .set("Authorization", &format!("Bearer {token}"))
        .set("Content-Type", "application/json")
        .send_string("{}")
        .ok()?;
    let v: serde_json::Value = r.into_json().ok()?;
    windows_from_direct(&v)
}

fn windows_from_direct(v: &serde_json::Value) -> Option<Vec<LimitWindow>> {
    let mut buckets: Vec<serde_json::Value> = Vec::new();
    if let Some(groups) = v.get("quotaGroups").and_then(|g| g.as_array()) {
        for g in groups {
            if let Some(bs) = g.get("buckets").and_then(|b| b.as_array()) {
                buckets.extend(bs.iter().cloned());
            }
        }
    }
    if let Some(bs) = v.get("buckets").and_then(|b| b.as_array()) {
        buckets.extend(bs.iter().cloned());
    }
    let out: Vec<LimitWindow> = buckets
        .iter()
        .filter_map(|b| {
            let limit = b.get("limit").and_then(|x| x.as_f64())?;
            let used = b.get("used").and_then(|x| x.as_f64())?;
            if limit <= 0.0 || used < 0.0 || used > limit * 1.5 {
                return None; // defensive: a reply of the wrong shape draws no ring
            }
            let label = b
                .get("displayName")
                .or_else(|| b.get("name"))
                .and_then(|x| x.as_str())
                .unwrap_or("Usage")
                .to_string();
            Some(LimitWindow {
                id: b.get("name").and_then(|x| x.as_str()).unwrap_or(&label).to_string(),
                label,
                used: (used / limit).clamp(0.0, 1.0),
                resets_at: parse_iso(b.get("resetTime")),
                duration_ms: quota_duration_ms(b),
                ..Default::default()
            })
        })
        .collect();
    if out.is_empty() {
        None
    } else {
        Some(out)
    }
}

// ---------------- 4. Fallback count ----------------

/// Today's MODEL steps across every install (UTC timestamps compared by local day)
pub fn requests_today() -> (u64, Option<u64>) {
    requests_in(&state_roots(), chrono::Local::now().date_naive())
}

fn requests_in(roots: &[PathBuf], today: chrono::NaiveDate) -> (u64, Option<u64>) {
    use chrono::{Local, TimeZone};
    let mut count = 0u64;
    let mut latest: Option<u64> = None;
    for e in roots.iter().filter_map(|r| std::fs::read_dir(r.join("brain")).ok()).flat_map(|rd| rd.flatten()) {
        let p = e.path().join(".system_generated").join("logs").join("transcript.jsonl");
        let Ok(text) = std::fs::read_to_string(&p) else { continue };
        for line in text.lines() {
            if !line.contains("\"MODEL\"") {
                continue;
            }
            let Ok(v) = serde_json::from_str::<serde_json::Value>(line) else { continue };
            if v.get("source").and_then(|x| x.as_str()) != Some("MODEL") {
                continue;
            }
            let Some(ts) = v.get("created_at").and_then(|x| x.as_str()) else { continue };
            let Ok(dt) = chrono::DateTime::parse_from_rfc3339(ts) else { continue };
            let ms = dt.timestamp_millis().max(0) as u64;
            latest = Some(latest.map_or(ms, |l| l.max(ms)));
            let local = Local.timestamp_millis_opt(ms as i64).single();
            if let Some(l) = local {
                if l.date_naive() == today {
                    count += 1;
                }
            }
        }
    }
    (count, latest)
}

// ---------------- Putting it together ----------------

struct Runtime {
    endpoint: Option<Endpoint>,
    ever_read: bool,
    cli_read_at: Option<Instant>,
}

impl Runtime {
    fn cli_due(&self) -> bool {
        self.cli_read_at.is_none_or(|at| at.elapsed() >= CLI_TTL)
    }
}

fn read_once(rt: &mut Runtime, prev: &UsageSnapshot, asked: bool) -> UsageSnapshot {
    let mut snap = UsageSnapshot::default();
    // 1. Local bridge (the cached endpoint first; the port changes on every launch, so a miss is normal)
    let mut bridge_err = String::new();
    let mut tried = false;
    if let Some(ep) = rt.endpoint.clone() {
        tried = true;
        match bridge_quota(&ep) {
            Ok(w) => {
                rt.ever_read = true;
                snap.status = "ok".into();
                snap.windows = w;
                snap.fetched_at = now_ms();
                snap.note = "via Antigravity".into();
                return snap;
            }
            Err(e) => {
                bridge_err = e;
                rt.endpoint = None;
            }
        }
    }
    if let Some(ep) = discover() {
        tried = true;
        match bridge_quota(&ep) {
            Ok(w) => {
                rt.endpoint = Some(ep);
                rt.ever_read = true;
                snap.status = "ok".into();
                snap.windows = w;
                snap.fetched_at = now_ms();
                snap.note = "via Antigravity".into();
                return snap;
            }
            Err(e) => bridge_err = e,
        }
    }
    if tried && !bridge_err.is_empty() {
        crate::applog(&format!("antigravity: local bridge failed ({bridge_err})"));
    }
    // 2. Closed: its own CLI, when someone asked and the last read is old enough
    if asked && rt.cli_due() {
        if let Some(agy) = crate::agy_cli::bundled_agy() {
            rt.cli_read_at = Some(Instant::now());
            match crate::agy_cli::read_quota_with(&agy) {
                Ok(w) => {
                    rt.ever_read = true;
                    snap.status = "ok".into();
                    snap.windows = w;
                    snap.fetched_at = now_ms();
                    snap.note = "via Antigravity CLI".into();
                    return snap;
                }
                Err(e) => crate::applog(&format!("antigravity: CLI read failed ({e})")),
            }
        }
    }
    // Read before: keep the last percentage instead of degrading to a count (8% → 31 looks broken)
    if rt.ever_read && !prev.windows.is_empty() {
        // The CLI answers while Antigravity is closed, so this reading's age is all there is to say
        if prev.note.starts_with("via Antigravity CLI") {
            return prev.clone();
        }
        snap = prev.clone();
        snap.status = "stale".into();
        snap.note = "Antigravity is closed — last reading kept".into();
        return snap;
    }
    // 3. Credential path
    let mut tier: Option<String> = None;
    match read_credentials() {
        Some(c) if !c.expired => match load_tier(&c.access_token) {
            Ok(t) => {
                tier = Some(t);
                if let Some(w) = direct_quota(&c.access_token) {
                    snap.status = "ok".into();
                    snap.windows = w;
                    snap.fetched_at = now_ms();
                    snap.note = format!("{} · via Google", tier.clone().unwrap_or_default());
                    return snap;
                }
            }
            Err(e) if e == "needsAuth" => {
                snap.status = "needsAuth".into();
                snap.note = "Antigravity's Google session was rejected — sign in again in Antigravity".into();
                return snap;
            }
            Err(e) => crate::applog(&format!("antigravity: loadCodeAssist {e}")),
        },
        Some(c) => {
            // Expired ≠ signed out: Antigravity refreshes it on its next run; auth_method stands in for the tier
            tier = Some(if c.auth_method == "consumer" { "Personal".into() } else { c.auth_method.clone() });
        }
        None => {}
    }
    // 4. Count fallback (derived: the card gets a ~ prefix and the ring draws only its track)
    let (n, latest) = requests_today();
    snap.status = "ok".into();
    snap.fetched_at = latest.unwrap_or_else(now_ms);
    snap.windows = vec![LimitWindow {
        id: "requests".into(),
        label: "Requests today · no limit published".into(),
        used: 0.0,
        resets_at: None,
        duration_ms: None,
        count: Some(n as i64),
        derived: true,
        ..Default::default()
    }];
    snap.note = match tier {
        Some(t) => format!("{t} · Google publishes no quota for this account"),
        None => "Open Antigravity to read its quota".into(),
    };
    snap
}

fn broadcast(app: &AppHandle, snap: UsageSnapshot) {
    let st = app.state::<AppState>();
    *st.antigravity.lock().unwrap() = snap.clone();
    persist(&snap);
    let _ = app.emit("antigravity", &snap);
}

/// True when someone asked for a reading, false when the time ran out. A hover counts only from
/// `hover_from`, when there is a CLI read to do.
fn sleep_interruptible(secs: u64, hover_from: Option<Instant>) -> bool {
    for _ in 0..secs {
        if REFRESH_LEGACY.swap(false, std::sync::atomic::Ordering::Relaxed) {
            return true;
        }
        let hovered = HOVERED.swap(false, std::sync::atomic::Ordering::Relaxed);
        if hovered && hover_from.is_some_and(|from| Instant::now() >= from) {
            return true;
        }
        std::thread::sleep(Duration::from_secs(1));
    }
    false
}

pub fn start(app: AppHandle) {
    if crate::agy_cli::find_agy().is_some() {
        start_cli(app);
    } else {
        start_legacy(app);
    }
}

fn poll_cli_accounts(app: &AppHandle, previous: &UsageSnapshot) -> UsageSnapshot {
    let Some(agy) = crate::agy_cli::find_agy().or_else(crate::agy_cli::bundled_agy) else {
        return UsageSnapshot {
            status: if previous.windows.is_empty() { "error".into() } else { "stale".into() },
            note: "Antigravity CLI is not installed".into(),
            ..previous.clone()
        };
    };
    let cfg = app.state::<AppState>().cfg.lock().unwrap().clone();
    let enabled_profiles: Vec<crate::antigravity_accounts::Profile> =
        crate::antigravity_accounts::profiles(&cfg)
            .into_iter()
            .filter(|p| p.enabled)
            .collect();
    let mut accounts = Vec::with_capacity(enabled_profiles.len());
    for p in enabled_profiles {
        let prev_acc = previous.accounts.iter().find(|a| a.id == p.id);
        let prev_windows = prev_acc
            .map(|a| a.windows.clone())
            .or_else(|| if p.id == "default" { Some(previous.windows.clone()) } else { None })
            .unwrap_or_default();
        let prev_fetched = prev_acc
            .map(|a| a.fetched_at)
            .unwrap_or_else(|| if p.id == "default" { previous.fetched_at } else { 0 });
        let mut address = p.address.clone();
        let polled = crate::antigravity_accounts::with_account_credentials(&p.id, || {
            let windows = crate::agy_cli::read_quota_with(&agy)?;
            let email = if address.is_none() {
                crate::agy_cli::read_login_email_with(&agy)
            } else {
                None
            };
            Ok((windows, email))
        });
        match polled {
            Ok((windows, discovered_email)) => {
                if let Some(ref addr) = discovered_email {
                    address = Some(addr.clone());
                    crate::antigravity_accounts::update_profile_address(app, &p.id, addr);
                }
                accounts.push(crate::usage::ClaudeAccountUsage {
                    id: p.id,
                    name: p.name,
                    status: "ok".into(),
                    note: "via Antigravity CLI".into(),
                    fetched_at: now_ms(),
                    address,
                    windows,
                    ..Default::default()
                });
            }
            Err(error) => {
                let status = if error == "needsAuth" {
                    "needsAuth".into()
                } else if prev_windows.is_empty() {
                    "error".into()
                } else {
                    "stale".into()
                };
                let note = if error == "needsAuth" {
                    "Sign in to Antigravity to see usage.".into()
                } else {
                    format!(
                        "via Antigravity CLI — {error}.{}",
                        if prev_windows.is_empty() { "" } else { " Last reading kept." }
                    )
                };
                accounts.push(crate::usage::ClaudeAccountUsage {
                    id: p.id,
                    name: p.name,
                    status,
                    note,
                    fetched_at: prev_fetched,
                    address,
                    windows: prev_windows,
                    ..Default::default()
                });
            }
        }
    }
    let primary = accounts
        .iter()
        .find(|a| a.status == "ok")
        .or_else(|| accounts.iter().find(|a| a.id == "default"))
        .or_else(|| accounts.first());
    match primary {
        Some(p) => UsageSnapshot {
            accounts: accounts.clone(),
            status: p.status.clone(),
            windows: p.windows.clone(),
            fetched_at: p.fetched_at,
            note: p.note.clone(),
            backoff_until: p.backoff_until,
        },
        None => UsageSnapshot {
            status: "absent".into(),
            ..Default::default()
        },
    }
}

fn start_cli(app: AppHandle) {
    let (sender, receiver) = std::sync::mpsc::sync_channel(1);
    *REFRESH_CLI.lock().unwrap() = Some(sender);

    std::thread::spawn(move || {
        {
            let st = app.state::<AppState>();
            let snap = st.antigravity.lock().unwrap().clone();
            let _ = app.emit("antigravity", &snap);
        }

        let mut last_attempt: Option<Instant> = None;

        loop {
            match receiver.recv_timeout(CLI_TTL) {
                Ok(()) | Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
                Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
            }
            if crate::antigravity_accounts::is_auth_busy() {
                continue;
            }
            let forced = FORCE_CLI.swap(false, std::sync::atomic::Ordering::AcqRel);
            let st = app.state::<AppState>();
            let previous = st.antigravity.lock().unwrap().clone();
            if !forced {
                if last_attempt.is_some_and(|last| last.elapsed() < CLI_TTL) {
                    continue;
                }
                if previous.status == "ok"
                    && !previous.windows.is_empty()
                    && now_ms().saturating_sub(previous.fetched_at) < CLI_TTL.as_millis() as u64
                {
                    continue;
                }
            }
            last_attempt = Some(Instant::now());

            let snap = poll_cli_accounts(&app, &previous);
            *st.antigravity.lock().unwrap() = snap.clone();
            persist(&snap);
            let _ = app.emit("antigravity", &snap);
        }
    });

    request_refresh();
}

fn start_legacy(app: AppHandle) {
    std::thread::spawn(move || {
        {
            let st = app.state::<AppState>();
            let snap = st.antigravity.lock().unwrap().clone();
            let _ = app.emit("antigravity", &snap);
        }
        if !legacy_present() {
            broadcast(&app, UsageSnapshot { status: "absent".into(), ..Default::default() });
            loop {
                sleep_interruptible(600, None);
                if legacy_present() {
                    break;
                }
            }
        }
        let mut rt = Runtime { endpoint: None, ever_read: false, cli_read_at: None };
        // A hidden ring has no use for a reading at launch, and no way to ask for one later
        let mut asked = {
            let st = app.state::<AppState>();
            let c = st.cfg.lock().unwrap();
            c.notch_slots.is_empty() || c.notch_slots.iter().any(|s| s.provider == "gemini")
        };
        loop {
            let prev = {
                let st = app.state::<AppState>();
                let s = st.antigravity.lock().unwrap().clone();
                s
            };
            let snap = read_once(&mut rt, &prev, asked);
            broadcast(&app, snap);
            let hover_from = (rt.endpoint.is_none() && crate::agy_cli::bundled_agy().is_some())
                .then(|| rt.cli_read_at.map_or_else(Instant::now, |at| at + CLI_TTL));
            asked = sleep_interruptible(POLL_SECS, hover_from);
        }
    });
}

/// For doctor: contains no secrets
pub fn probe() -> String {
    if let Some(agy) = crate::agy_cli::find_agy() {
        format!("Antigravity: official CLI installed at {}", agy.display())
    } else {
        legacy_probe()
    }
}

fn legacy_probe() -> String {
    let roots = state_roots();
    let cred = read_credentials();
    let ep = discover();
    format!(
        "Antigravity: state dirs {} | Credential Manager gemini:antigravity {} | local server {}",
        if roots.is_empty() {
            "none under ~/.gemini".to_string()
        } else {
            roots.iter().map(|p| p.display().to_string()).collect::<Vec<_>>().join(", ")
        },
        match cred {
            Some(c) => format!("found ({}, {})", c.auth_method, if c.expired { "expired" } else { "valid" }),
            None => "not found".into(),
        },
        match ep {
            Some(e) => format!("running, ports {:?}", e.ports),
            None => "not running".into(),
        }
    )
}

#[cfg(test)]
mod tests {
    use super::{requests_in, state_roots_in};
    use std::path::{Path, PathBuf};

    // Environment changes stay in a child test process, away from parallel unit tests.
    #[test]
    fn local_bridge_proxy_transport() {
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "antigravity::tests::proxy_transport_child", "--nocapture"])
            .env("CODENOTCH_PROXY_TEST_CHILD", "1")
            .output()
            .unwrap();
        assert!(output.status.success(), "{}{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
    }

    #[test]
    fn proxy_transport_child() {
        if std::env::var_os("CODENOTCH_PROXY_TEST_CHILD").is_none() {
            return;
        }

        use std::io::{Read, Write};
        use std::net::TcpListener;
        use std::thread;
        use std::time::{Duration, Instant};

        fn capture() -> (u16, thread::JoinHandle<Option<Vec<u8>>>) {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            listener.set_nonblocking(true).unwrap();
            let handle = thread::spawn(move || {
                let deadline = Instant::now() + Duration::from_secs(2);
                while Instant::now() < deadline {
                    match listener.accept() {
                        Ok((mut stream, _)) => {
                            stream.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
                            let mut buf = [0; 1024];
                            let len = stream.read(&mut buf).unwrap_or(0);
                            let _ = stream.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n");
                            return Some(buf[..len].to_vec());
                        }
                        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => thread::sleep(Duration::from_millis(5)),
                        Err(e) => panic!("local listener: {e}"),
                    }
                }
                None
            });
            (port, handle)
        }

        for key in ["ALL_PROXY", "all_proxy", "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy"] {
            std::env::remove_var(key);
        }
        let (proxy_port, proxy) = capture();
        let (bridge_port, bridge) = capture();
        std::env::set_var("HTTPS_PROXY", format!("http://127.0.0.1:{proxy_port}"));
        std::env::set_var("NO_PROXY", "localhost,127.0.0.1");
        assert!(super::local_agent().is_some(), "local TLS setup failed");
        let _ = super::bridge_quota(&super::Endpoint { ports: vec![bridge_port], csrf: "fixture".into(), tls: true });
        let bridge_bytes = bridge.join().unwrap();
        let proxy_bytes = proxy.join().unwrap();
        assert!(bridge_bytes.is_some(), "bridge did not connect directly; proxy CONNECT observed: {}",
            proxy_bytes.as_deref().is_some_and(|b| b.starts_with(b"CONNECT 127.0.0.1:")));
        assert!(proxy_bytes.is_none(), "bridge contacted the proxy");

        let (proxy_port, proxy) = capture();
        std::env::set_var("HTTPS_PROXY", format!("http://127.0.0.1:{proxy_port}"));
        let agent = ureq::AgentBuilder::new().timeout(Duration::from_secs(2)).build();
        let _ = agent.get("https://example.invalid/fixture").call();
        assert!(proxy.join().unwrap().as_deref().is_some_and(|b| b.starts_with(b"CONNECT example.invalid:443 ")));

        std::env::remove_var("HTTPS_PROXY");
        let (bridge_port, bridge) = capture();
        let _ = super::bridge_quota(&super::Endpoint { ports: vec![bridge_port], csrf: "fixture".into(), tls: true });
        assert!(bridge.join().unwrap().is_some());
    }

    #[test]
    fn quota_sources_use_cadence_fields_and_keep_unknown_lanes_unknown() {
        let buckets = serde_json::json!([
            {"bucketId": "gemini-5h", "remainingFraction": 0.8, "limit": 100, "used": 20},
            {"bucketId": "opaque", "window": "weekly", "remainingFraction": 0.8, "limit": 100, "used": 20},
            {"bucketId": "opaque", "displayName": "Five Hour Limit Remaining", "remainingFraction": 0.8, "limit": 100, "used": 20},
            {"bucketId": "gemini-hourly", "displayName": "Weekly Limit Remaining", "remainingFraction": 0.8, "limit": 100, "used": 20},
            {"bucketId": "gemini", "remainingFraction": 0.8, "limit": 100, "used": 20},
            {"bucketId": "biweekly", "remainingFraction": 0.8, "limit": 100, "used": 20}
        ]);
        let expected = [Some(super::FIVE_HOURS_MS), Some(super::SEVEN_DAYS_MS),
            Some(super::FIVE_HOURS_MS), Some(super::SEVEN_DAYS_MS), None, None];
        for (bucket, expected) in buckets.as_array().unwrap().iter().zip(expected) {
            for envelope in [
                serde_json::json!({"buckets": [bucket]}),
                serde_json::json!({"quotaGroups": [{"buckets": [bucket]}]}),
            ] {
                let direct = super::windows_from_direct(&envelope).unwrap();
                assert_eq!(direct.len(), 1);
                assert_eq!(direct[0].duration_ms, expected, "direct: {bucket}");
            }
            let bridge = super::windows_from_bridge(&serde_json::json!({"response": {"groups": [{
                "displayName": "Gemini Models", "buckets": [bucket]
            }]}}));
            assert_eq!(bridge.len(), 1);
            assert_eq!(bridge[0].duration_ms, expected, "bridge: {bucket}");
        }
    }

    #[test]
    fn lane_durations_recognize_aliases_without_matching_arbitrary_substrings() {
        for lane in ["session", "gemini_5h", "3p-hourly", "5-hour", "Five Hour Limit", "Gemini Models Five Hour Limit"] {
            assert_eq!(super::lane_duration_ms(lane), Some(super::FIVE_HOURS_MS), "{lane}");
        }
        for lane in ["weekly", "3p-weekly", "Gemini Models Weekly Limit Remaining"] {
            assert_eq!(super::lane_duration_ms(lane), Some(super::SEVEN_DAYS_MS), "{lane}");
        }
        for lane in ["requests", "monthly", "biweekly", "5h-preview", "hourly-preview", "gemini"] {
            assert_eq!(super::lane_duration_ms(lane), None, "{lane}");
        }
    }

    struct Home(PathBuf);
    impl Home {
        fn new(name: &str) -> Self {
            let p = std::env::temp_dir().join(format!("codenotch-ag-{}-{name}", std::process::id()));
            let _ = std::fs::remove_dir_all(&p);
            std::fs::create_dir_all(p.join(".gemini")).unwrap();
            Home(p)
        }
        fn flavour(&self, name: &str) -> PathBuf {
            let d = self.0.join(".gemini").join(name);
            std::fs::create_dir_all(&d).unwrap();
            d
        }
    }
    impl Drop for Home {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn names(roots: &[PathBuf]) -> Vec<String> {
        roots.iter().map(|p| p.file_name().unwrap().to_string_lossy().into_owned()).collect()
    }

    fn trajectory(root: &Path, id: &str, lines: &[String]) {
        let logs = root.join("brain").join(id).join(".system_generated").join("logs");
        std::fs::create_dir_all(&logs).unwrap();
        std::fs::write(logs.join("transcript.jsonl"), lines.join("\n")).unwrap();
    }

    fn step(source: &str, at: chrono::DateTime<chrono::Utc>) -> String {
        format!(r#"{{"source":"{source}","created_at":"{}"}}"#, at.to_rfc3339())
    }

    fn today() -> chrono::NaiveDate {
        chrono::Local::now().date_naive()
    }

    #[test]
    fn no_gemini_directory_means_no_roots() {
        let missing = std::env::temp_dir().join(format!("codenotch-ag-{}-missing", std::process::id()));
        assert!(state_roots_in(&missing).is_empty());
    }

    #[test]
    fn an_ide_only_install_is_found() {
        let h = Home::new("ide");
        h.flavour("antigravity-ide");
        h.flavour("config");
        assert_eq!(names(&state_roots_in(&h.0)), ["antigravity-ide"]);
    }

    #[test]
    fn the_legacy_layout_still_works() {
        let h = Home::new("legacy");
        h.flavour("antigravity");
        assert_eq!(names(&state_roots_in(&h.0)), ["antigravity"]);
    }

    #[test]
    fn every_flavour_is_found_and_nothing_else() {
        let h = Home::new("all");
        for f in ["antigravity-cli", "antigravity", "antigravity-ide", "antigravity-backup", "config"] {
            h.flavour(f);
        }
        std::fs::write(h.0.join(".gemini").join("antigravity-notes.txt"), "").unwrap();
        assert_eq!(
            names(&state_roots_in(&h.0)),
            ["antigravity", "antigravity-backup", "antigravity-cli", "antigravity-ide"]
        );
    }

    #[test]
    fn requests_are_summed_across_installs() {
        let h = Home::new("sum");
        let now = chrono::Utc::now();
        let old = now - chrono::TimeDelta::days(3);
        trajectory(&h.flavour("antigravity-ide"), "a", &[step("MODEL", now), step("USER", now), step("MODEL", old)]);
        trajectory(&h.flavour("antigravity-cli"), "b", &[step("MODEL", now), step("MODEL", now)]);
        let (count, latest) = requests_in(&state_roots_in(&h.0), today());
        assert_eq!(count, 3);
        assert_eq!(latest, Some(now.timestamp_millis() as u64));
    }

    #[test]
    fn an_empty_first_install_does_not_hide_the_next() {
        // #84's trap: antigravity-ide/brain existed and was empty while the transcripts sat in
        // antigravity-cli, so "the first that exists" read zero.
        let h = Home::new("trap");
        std::fs::create_dir_all(h.flavour("antigravity-ide").join("brain")).unwrap();
        trajectory(&h.flavour("antigravity-cli"), "c", &[step("MODEL", chrono::Utc::now())]);
        assert_eq!(requests_in(&state_roots_in(&h.0), today()).0, 1);
    }

    #[test]
    fn lanes_are_grouped_by_model_and_named_five_hour_first() {
        // The shape the language server answered with on a real machine
        let reply = serde_json::json!({ "response": { "groups": [
            { "displayName": "Gemini Models", "buckets": [
                { "bucketId": "gemini-weekly", "remainingFraction": 0.97 },
                { "bucketId": "gemini-5h", "remainingFraction": 1.0 } ] },
            { "displayName": "Claude and GPT models", "buckets": [
                { "bucketId": "3p-weekly", "remainingFraction": 1.0 },
                { "bucketId": "3p-5h", "remainingFraction": 1.0 } ] } ] } });
        let windows = super::windows_from_bridge(&reply);
        assert_eq!(windows.iter().map(|w| w.duration_ms).collect::<Vec<_>>(),
            [Some(super::FIVE_HOURS_MS), Some(super::SEVEN_DAYS_MS),
             Some(super::FIVE_HOURS_MS), Some(super::SEVEN_DAYS_MS)]);
        let lanes: Vec<String> = windows
            .into_iter()
            .map(|w| format!("{} › {} ({})", w.group.unwrap_or_default(), w.label, w.id))
            .collect();
        assert_eq!(
            lanes,
            [
                "Gemini Models › 5-hour Limit (gemini-5h)",
                "Gemini Models › Weekly Limit (gemini-weekly)",
                "Claude and GPT models › 5-hour Limit (3p-5h)",
                "Claude and GPT models › Weekly Limit (3p-weekly)",
            ]
        );
    }

    #[test]
    fn a_cli_read_is_due_at_first_and_then_once_per_ttl() {
        use std::time::{Duration, Instant};
        let runtime = |cli_read_at| super::Runtime { endpoint: None, ever_read: false, cli_read_at };
        assert!(runtime(None).cli_due());
        assert!(!runtime(Some(Instant::now())).cli_due());
        let long_ago = Instant::now().checked_sub(super::CLI_TTL + Duration::from_secs(1));
        if long_ago.is_some() {
            assert!(runtime(long_ago).cli_due());
        }
    }

    #[test]
    fn a_hover_wakes_the_poller_only_when_a_cli_read_is_due() {
        use std::sync::atomic::Ordering::Relaxed;
        use std::time::{Duration, Instant};
        let now = Instant::now();
        super::HOVERED.store(true, Relaxed);
        assert!(!super::sleep_interruptible(1, None));
        super::HOVERED.store(true, Relaxed);
        assert!(!super::sleep_interruptible(1, Some(now + Duration::from_secs(60))));
        super::HOVERED.store(true, Relaxed);
        assert!(super::sleep_interruptible(1, Some(now)));
    }

    #[test]
    fn a_flag_is_read_after_a_space_or_an_equals_sign() {
        assert_eq!(super::flag_value("x --csrf_token abc --y", "--csrf_token").as_deref(), Some("abc"));
        assert_eq!(super::flag_value("x --csrf_token=abc --y", "--csrf_token").as_deref(), Some("abc"));
        assert_eq!(super::flag_value("x --csrf_token_file=abc", "--csrf_token"), None);
        assert_eq!(super::flag_value("x --csrf_token", "--csrf_token"), None);
    }

    #[test]
    fn the_ides_language_server_comes_first_then_agys_hub() {
        // The hub's flags as VS Code's Antigravity extension passed them on a real machine
        let hub = "9052\tC:\\Users\\me\\.gemini\\bin\\agy.exe --hub --hub-port=60487 --app_data_dir=antigravity --csrf_token=hub-token --add-dir=d:\\code";
        let ide = "4410\tC:\\Antigravity\\resources\\bin\\language_server_windows_x64.exe --csrf_token ide-token --https_server_port 0";
        let cli = "7000\tC:\\Users\\me\\AppData\\Local\\agy\\bin\\agy.exe --print /usage";
        assert_eq!(super::server_in(&format!("{cli}\n{hub}")), Some((9052, "hub-token".into())));
        assert_eq!(super::server_in(&format!("{hub}\n{ide}")), Some((4410, "ide-token".into())));
        assert_eq!(super::server_in(cli), None);
    }

    #[cfg(windows)]
    #[test]
    fn a_hub_file_names_the_live_port_and_its_token() {
        // language_server 2.36 stopped putting the token on its command line and writes this file
        // instead. One file is left behind per run, so only the hub whose port still answers counts.
        let home = std::env::temp_dir().join(format!("codenotch-hub-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        let daemon = home.join(".gemini").join("antigravity").join("daemon");
        std::fs::create_dir_all(&daemon).unwrap();
        std::fs::write(daemon.join("hub_60939.json"),
            r#"{"pid":57164,"httpsPort":60938,"httpPort":60939,"lsVersion":"2.36.0","csrfToken":"live-token"}"#)
            .unwrap();
        let roots = super::state_roots_in(&home);
        assert_eq!(
            super::hub_endpoint_in(&roots, &[60938]),
            Some(super::Endpoint { ports: vec![60938], csrf: "live-token".into(), tls: true }),
            "the listening port is the endpoint, with the token beside it"
        );

        // The file a closed IDE left behind names a port that answers nothing.
        assert_eq!(super::hub_endpoint_in(&roots, &[50001]), None);

        // Newest first: a fresh run's hub wins over the older one still in the directory.
        std::fs::write(daemon.join("hub_50001.json"), r#"{"httpsPort":50001,"csrfToken":"newer-token"}"#)
            .unwrap();
        assert_eq!(
            super::hub_endpoint_in(&roots, &[60938, 50001]),
            Some(super::Endpoint { ports: vec![50001], csrf: "newer-token".into(), tls: true })
        );
        // …and is skipped when that port is gone, rather than hiding the one that still works.
        assert_eq!(
            super::hub_endpoint_in(&roots, &[60938]),
            Some(super::Endpoint { ports: vec![60938], csrf: "live-token".into(), tls: true })
        );

        // Without a token the hub answers 401; the command line remains the fallback then.
        std::fs::write(daemon.join("hub_50001.json"), r#"{"httpsPort":50001}"#).unwrap();
        assert_eq!(super::hub_endpoint_in(&roots, &[50001]), None);

        // Antigravity 2.43 publishes a plain-HTTP port and leaves httpsPort at 0.
        std::fs::write(daemon.join("hub_50001.json"),
            r#"{"httpsPort":0,"httpPort":50001,"csrfToken":"http-token"}"#).unwrap();
        assert_eq!(
            super::hub_endpoint_in(&roots, &[50001]),
            Some(super::Endpoint { ports: vec![50001], csrf: "http-token".into(), tls: false })
        );

        let _ = std::fs::remove_dir_all(&home);
    }
}
