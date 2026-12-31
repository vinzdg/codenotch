//! Official Antigravity CLI adapter using native Windows ConPTY.
//!
//! Executes `agy --print /usage` without keeping the full Antigravity IDE running.
//! Windows direct redirected pipes historically return empty output for Antigravity;
//! this module attaches the process to a native Windows Pseudo Console (ConPTY),
//! bounded inside a Windows JobObject with cleanup of all descendant processes on exit or timeout.
//!
//! Output is drained concurrently with bounded storage (64 KB) and sanitized of
//! terminal ANSI escape codes and CR characters.

use crate::usage::{LimitWindow, UsageSnapshot};
use std::path::{Path, PathBuf};
use std::time::Duration;

#[cfg(windows)]
use std::os::windows::ffi::OsStrExt;

/// Discover installed official Antigravity CLI (`agy.exe`).
/// Checks `%LOCALAPPDATA%\agy\bin\agy.exe` and `PATH` only (only `.exe` binaries).
pub fn find_agy() -> Option<PathBuf> {
    if let Some(local) = dirs::data_local_dir() {
        let candidate = local.join("agy").join("bin").join("agy.exe");
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    if let Some(path_var) = std::env::var_os("PATH") {
        return find_agy_in(&std::env::split_paths(&path_var).filter(|p| p.is_absolute()).collect::<Vec<_>>());
    }
    None
}

/// The copy Antigravity IDE and VS Code's extension install, and run as `--hub`. Not part of
/// `find_agy`: an install it finds reads through the CLI alone, and this one has a live server to
/// read from whenever Antigravity is open.
pub fn bundled_agy() -> Option<PathBuf> {
    bundled_agy_in(&dirs::home_dir()?)
}

fn bundled_agy_in(home: &Path) -> Option<PathBuf> {
    Some(home.join(".gemini").join("bin").join("agy.exe")).filter(|p| p.is_file())
}

/// Helper for testing discovery in explicit directories without touching environment.
fn find_agy_in(dirs: &[PathBuf]) -> Option<PathBuf> {
    for dir in dirs {
        let candidate = dir.join("agy.exe");
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

/// Strips ANSI escape sequences (CSI, OSC, 2-character escapes) and normalizes line endings.
fn sanitize_terminal_output(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut chars = input.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' {
            match chars.peek() {
                Some(&'[') => {
                    chars.next();
                    // CSI sequence: consumes parameter and intermediate bytes, ends with 0x40..=0x7E
                    while let Some(&next) = chars.peek() {
                        chars.next();
                        if ('\x40'..='\x7e').contains(&next) {
                            break;
                        }
                    }
                }
                Some(&']') => {
                    chars.next();
                    // OSC sequence: consumes until BEL (\x07) or ST (\x1b\\)
                    while let Some(next) = chars.next() {
                        if next == '\x07' {
                            break;
                        }
                        if next == '\x1b' && chars.peek() == Some(&'\\') {
                            chars.next();
                            break;
                        }
                    }
                }
                Some(&next) if ('\x40'..='\x5f').contains(&next) => {
                    // 2-character escape sequence Fe
                    chars.next();
                }
                _ => {}
            }
        } else if c == '\r' {
            if chars.peek() == Some(&'\n') {
                // CRLF -> keep \n on next iteration
                continue;
            } else {
                out.push('\n');
            }
        } else {
            out.push(c);
        }
    }
    out
}

fn parse_quota_json(text: &str) -> Option<Vec<LimitWindow>> {
    let v: serde_json::Value = serde_json::from_str(text).ok()?;
    let groups = v
        .pointer("/command/data/groups")
        .or_else(|| v.pointer("/response/groups"))
        .and_then(|g| g.as_array())?;
    let mut out = Vec::new();
    for g in groups {
        let gname = g.get("name").or_else(|| g.get("displayName")).and_then(|x| x.as_str());
        let is_carbon_group = gname.is_some_and(|n| n.to_lowercase().contains("carbon"));
        let Some(buckets) = g.get("buckets").and_then(|b| b.as_array()) else { continue };
        for b in buckets {
            let Some(rem) = b
                .get("remaining_fraction")
                .or_else(|| b.get("remainingFraction"))
                .and_then(|x| x.as_f64())
            else {
                continue;
            };
            if !rem.is_finite() || !(0.0..=1.0).contains(&rem) {
                continue;
            }
            let bname = b.get("name").or_else(|| b.get("displayName")).and_then(|x| x.as_str());
            let raw_id = b
                .get("id")
                .or_else(|| b.get("bucketId"))
                .and_then(|x| x.as_str())
                .or(gname)
                .unwrap_or("quota");
            let window_hint = b.get("window").and_then(|x| x.as_str());
            let is_carbon = is_carbon_group
                || raw_id.to_lowercase().contains("carbon")
                || bname.is_some_and(|n| n.to_lowercase().contains("carbon"));
            let resets_at = b
                .get("reset_time")
                .or_else(|| b.get("resetTime"))
                .and_then(|x| x.as_str())
                .filter(|s| !s.trim().is_empty())
                .and_then(|s| parse_reset_time(s).ok())
                .filter(|&ms| ms > 0)
                .map(|ms| ms as u64);
            if is_carbon {
                out.push(LimitWindow {
                    label: "Carbon".into(),
                    group: Some("Claude and GPT models".into()),
                    duration_ms: window_hint
                        .and_then(crate::antigravity::lane_duration_ms)
                        .or_else(|| crate::antigravity::lane_duration_ms(raw_id))
                        .or(Some(crate::usage::SEVEN_DAYS_MS)),
                    id: "Claude and GPT models Carbon Weekly Limit".into(),
                    used: (1.0 - rem).clamp(0.0, 1.0),
                    resets_at,
                    ..Default::default()
                });
                continue;
            }
            let lane_src = window_hint.unwrap_or(raw_id);
            let lane = crate::antigravity::lane_name(lane_src)
                .or_else(|| bname.and_then(crate::antigravity::lane_name));
            let canonical_id = match (gname, lane) {
                (Some(g), Some("Weekly Limit")) => format!("{g} Weekly Limit"),
                (Some(g), Some("5-hour Limit")) => format!("{g} Five Hour Limit"),
                _ => raw_id.to_string(),
            };
            let duration_ms = window_hint
                .and_then(crate::antigravity::lane_duration_ms)
                .or_else(|| crate::antigravity::lane_duration_ms(raw_id))
                .or_else(|| bname.and_then(crate::antigravity::lane_duration_ms));
            out.push(LimitWindow {
                label: lane.or(gname).or(bname).unwrap_or("Usage").to_string(),
                group: gname.map(String::from),
                duration_ms,
                id: canonical_id,
                used: (1.0 - rem).clamp(0.0, 1.0),
                resets_at,
                ..Default::default()
            });
        }
    }
    if out.is_empty() {
        return None;
    }
    crate::antigravity::order_lanes(&mut out);
    Some(out)
}

fn parse_quota(text: &str) -> Result<Vec<LimitWindow>, String> {
    let clean = sanitize_terminal_output(text);
    let trimmed = clean.trim();
    if trimmed.starts_with('{') {
        if let Some(windows) = parse_quota_json(trimmed) {
            return Ok(windows);
        }
    }
    let has_header = clean.lines().any(|line| line.trim() == "Quota:");
    let has_tsv_rows = clean
        .lines()
        .any(|line| line.contains('\t') && (line.contains("Limit Remaining") || (line.to_lowercase().contains("carbon") && line.contains("Limit"))));
    if !has_header && !has_tsv_rows {
        return Err("CLI did not return a quota report".into());
    }
    let mut out = Vec::new();
    for line in clean
        .lines()
        .filter(|line| line.contains("Limit Remaining") || (line.to_lowercase().contains("carbon") && line.contains("Limit")))
    {
        // agy 1.5.23 prints an unavailable lane as `disabled`, with no percentage and no
        // reset. That lane has no reading; skip it instead of voiding the whole report.
        if !line.contains('%')
            && line.split_whitespace().any(|t| t.eq_ignore_ascii_case("disabled"))
        {
            continue;
        }
        let (left, reset) = line.rsplit_once('%').ok_or("Invalid CLI quota row")?;
        let (label, remaining_str) = left
            .trim()
            .rsplit_once(char::is_whitespace)
            .ok_or("Missing quota percentage")?;
        let remaining = remaining_str
            .parse::<f64>()
            .map_err(|_| "Invalid quota percentage")?;
        if !remaining.is_finite() || !(0.0..=100.0).contains(&remaining) {
            return Err("Quota percentage is out of range".into());
        }
        let resets_at = if reset.trim().is_empty() {
            None
        } else {
            // agy 1.5.16 prints an untouched lane (100% left, no window started) with the Unix
            // epoch, `1970-01-01T00:00:00Z`, as its reset: that lane has no reset yet. On a lane
            // in use the epoch is still a bad reading.
            match parse_reset_time(reset)? {
                0 if remaining == 100.0 => None,
                r if r > 0 => Some(r as u64),
                _ => return Err("Invalid quota reset time".into()),
            }
        };
        let label = label.split_whitespace().collect::<Vec<_>>().join(" ");
        if label.to_lowercase().contains("carbon") {
            out.push(LimitWindow {
                label: "Carbon".into(),
                group: Some("Claude and GPT models".into()),
                duration_ms: crate::antigravity::lane_duration_ms(&label).or(Some(crate::usage::SEVEN_DAYS_MS)),
                id: "Claude and GPT models Carbon Weekly Limit".into(),
                used: ((100.0 - remaining) / 100.0).clamp(0.0, 1.0),
                resets_at,
                ..Default::default()
            });
            continue;
        }
        let label = label
            .strip_suffix(" Remaining")
            .ok_or("Unknown quota label")?
            .to_string();
        let short_label = label
            .replace(" Models", "")
            .replace(" models", "")
            .replace(" and ", "/")
            .replace(" Weekly Limit", " · Weekly")
            .replace(" Five Hour Limit", " · 5h");
        let group = [" Weekly Limit", " Five Hour Limit"]
            .iter()
            .find_map(|s| label.strip_suffix(s))
            .map(String::from);
        let lane = crate::antigravity::lane_name(&label).filter(|_| group.is_some());
        out.push(LimitWindow {
            label: lane.map_or(short_label, String::from),
            group,
            duration_ms: crate::antigravity::lane_duration_ms(&label),
            id: label,
            used: ((100.0 - remaining) / 100.0).clamp(0.0, 1.0),
            resets_at,
            ..Default::default()
        });
    }
    if out.is_empty() {
        return Err("CLI returned no recognised quota windows".into());
    }
    crate::antigravity::order_lanes(&mut out);
    Ok(out)
}

/// CLI 1.2.16 prints wall-clock times with a display timezone abbreviation.
/// Resolve those in the host timezone at the reset date, not today's UTC offset.
fn parse_reset_time(text: &str) -> Result<i64, String> {
    use chrono::TimeZone;
    parse_reset_time_with(text, |local| {
        chrono::Local.from_local_datetime(local).map(|dt| dt.fixed_offset())
    })
}

fn parse_reset_time_with(
    text: &str,
    resolve_local: impl FnOnce(&chrono::NaiveDateTime) -> chrono::LocalResult<chrono::DateTime<chrono::FixedOffset>>,
) -> Result<i64, String> {
    use chrono::{DateTime, LocalResult, NaiveDateTime};

    let text = text.trim();
    if let Ok(dt) = DateTime::parse_from_rfc3339(text) {
        return Ok(dt.timestamp_millis());
    }

    let parts: Vec<_> = text.split_whitespace().collect();
    if parts.len() != 3 {
        return Err("Invalid quota reset time".into());
    }
    let local_text = format!("{} {}", parts[0], parts[1]);
    let local = NaiveDateTime::parse_from_str(&local_text, "%Y-%m-%d %H:%M")
        .map_err(|_| "Invalid quota reset time")?;
    // Require the advertised format; Chrono also accepts unpadded fields.
    if local.format("%Y-%m-%d %H:%M").to_string() != local_text {
        return Err("Invalid quota reset time".into());
    }
    let zone = parts[2];
    if matches!(zone, "UTC" | "GMT" | "Z") {
        return Ok(local.and_utc().timestamp_millis());
    }
    // A zone with no abbreviation (Bangkok, Sri Lanka, Nepal) is labelled by its
    // UTC offset instead: "+07", "+0530", "+0545". An offset, unlike an
    // abbreviation, is unambiguous, and it is the one the CLI applied.
    if zone.starts_with(['+', '-']) {
        let offset = numeric_zone_offset(zone).ok_or("Invalid quota reset timezone")?;
        return match local.and_local_timezone(offset) {
            LocalResult::Single(dt) => Ok(dt.timestamp_millis()),
            _ => Err("Invalid quota reset time".into()),
        };
    }
    if !zone.bytes().all(|c| c.is_ascii_alphabetic()) {
        return Err("Invalid quota reset timezone".into());
    }
    // Abbreviations such as CST are not globally unique. The CLI runs locally,
    // so its display label is not a timezone database key or a fixed offset.
    match resolve_local(&local) {
        LocalResult::Single(dt) => Ok(dt.timestamp_millis()),
        LocalResult::Ambiguous(_, _) => Err("Ambiguous local quota reset time".into()),
        LocalResult::None => Err("Invalid local quota reset time".into()),
    }
}

/// Reads a `±HH` or `±HHMM` zone label. No real zone is further than 14 hours
/// from UTC, so anything beyond that is not an offset.
fn numeric_zone_offset(zone: &str) -> Option<chrono::FixedOffset> {
    let (sign, digits) = match zone.strip_prefix('+') {
        Some(digits) => (1, digits),
        None => (-1, zone.strip_prefix('-')?),
    };
    if !matches!(digits.len(), 2 | 4) || !digits.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let hours: i32 = digits[..2].parse().ok()?;
    let minutes: i32 = digits[2..].parse().unwrap_or(0);
    if hours > 14 || minutes > 59 || (hours == 14 && minutes != 0) {
        return None;
    }
    chrono::FixedOffset::east_opt(sign * (hours * 3600 + minutes * 60))
}

/// Atomically writes data to `dest` by writing to a temporary file in the same directory,
/// syncing data to disk, and renaming to replace destination. If any step fails, the
/// existing destination is preserved untouched.
fn atomic_write(dest: &Path, data: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let id = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let file_name = dest.file_name().and_then(|n| n.to_str()).unwrap_or("cache");
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let temp_name = format!("{file_name}.tmp.{}.{}.{}", std::process::id(), now, id);
    let temp_path = dest.with_file_name(temp_name);

    let write_and_sync = || -> std::io::Result<()> {
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temp_path)?;
        file.write_all(data)?;
        file.sync_all()?;
        Ok(())
    };

    if let Err(e) = write_and_sync() {
        let _ = std::fs::remove_file(&temp_path);
        return Err(e);
    }

    if let Err(e) = std::fs::rename(&temp_path, dest) {
        let _ = std::fs::remove_file(&temp_path);
        return Err(e);
    }

    Ok(())
}

/// Serializes snapshot as JSON and atomically saves to `dest`.
pub fn save_persisted_to(dest: &Path, snap: &UsageSnapshot) -> std::io::Result<()> {
    let text = serde_json::to_string_pretty(snap)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
    atomic_write(dest, text.as_bytes())
}

/// Quotes a command line argument according to Windows CommandLineToArgvW rules.
fn quote_arg(arg: &str) -> String {
    if arg.is_empty() {
        return "\"\"".to_string();
    }
    if !arg.contains([' ', '\t', '\n', '\x0b', '\"']) {
        return arg.to_string();
    }
    let mut res = String::with_capacity(arg.len() + 2);
    res.push('"');
    let mut backslashes = 0;
    for c in arg.chars() {
        if c == '\\' {
            backslashes += 1;
        } else {
            for _ in 0..(if c == '"' {backslashes * 2 + 1} else {backslashes}) { res.push('\\'); }
            backslashes = 0;
            res.push(c);
        }
    }
    for _ in 0..backslashes * 2 {
        res.push('\\');
    }
    res.push('"');
    res
}

/// When its 15-minute check is due, `agy` starts a background updater, and started from Codenotch,
/// which has no console to lend it, that updater opens a terminal window: the flash at the first read
/// of the day. Updating `agy` is for Antigravity and the CLI's own runs to do. It takes "true" and
/// ignores "1".
const NO_AUTO_UPDATE: (&str, &str) = ("AGY_CLI_DISABLE_AUTO_UPDATE", "true");

/// This process's environment plus `extra`, as the sorted, double-NUL-terminated UTF-16 block
/// `CreateProcessW` takes with `CREATE_UNICODE_ENVIRONMENT`
#[cfg_attr(not(windows), allow(dead_code))]
fn environment_block(vars: impl IntoIterator<Item = (String, String)>, extra: (&str, &str)) -> Vec<u16> {
    let mut vars: Vec<(String, String)> = vars
        .into_iter()
        .filter(|(k, _)| !k.is_empty() && !k.eq_ignore_ascii_case(extra.0))
        .chain(std::iter::once((extra.0.to_string(), extra.1.to_string())))
        .collect();
    vars.sort_by_key(|(k, _)| k.to_uppercase());
    let mut block: Vec<u16> = vars
        .iter()
        .flat_map(|(k, v)| format!("{k}={v}").encode_utf16().chain(std::iter::once(0)).collect::<Vec<_>>())
        .collect();
    block.push(0);
    block
}

/// Spawns a hidden process connected to a native Windows ConPTY (Pseudo Console) inside a JobObject.
/// Drains up to 64 KB of stdout concurrently, enforces timeout, and cleans up all descendants.
#[cfg(windows)]
fn run_cmd_conpty(
    program: &Path,
    args: &[&str],
    cwd: Option<&Path>,
    timeout: Duration,
) -> Result<String, String> {
    use std::io::Read;
    use std::os::windows::io::FromRawHandle;
    use windows::core::{PCWSTR, PWSTR};
    use windows::Win32::Foundation::{
        CloseHandle, SetHandleInformation, HANDLE, HANDLE_FLAG_INHERIT, WAIT_OBJECT_0,
    };
    use windows::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, SetInformationJobObject,
        TerminateJobObject, JobObjectExtendedLimitInformation,
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    };
    use windows::Win32::System::Pipes::CreatePipe;
    use windows::Win32::System::Threading::{
        CreateProcessW, GetExitCodeProcess, ResumeThread, WaitForSingleObject,
        CREATE_SUSPENDED, CREATE_UNICODE_ENVIRONMENT, DETACHED_PROCESS, PROCESS_INFORMATION,
        STARTF_USESHOWWINDOW, STARTF_USESTDHANDLES, STARTUPINFOW,
    };

    if !program.is_file() {
        return Err(format!("Program not found: {}", program.display()));
    }

    struct Job(HANDLE);
    impl Drop for Job {
        fn drop(&mut self) {
            unsafe {
                let _ = CloseHandle(self.0);
            }
        }
    }

    let job = unsafe {
        let h = CreateJobObjectW(None, PCWSTR::null())
            .map_err(|e| format!("Cannot create CLI process job: {e}"))?;
        let job = Job(h);
        let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        SetInformationJobObject(
            job.0,
            JobObjectExtendedLimitInformation,
            &limits as *const _ as *const _,
            std::mem::size_of_val(&limits) as u32,
        )
        .map_err(|e| format!("Cannot configure CLI process job limits: {e}"))?;
        job
    };

    let mut in_read = HANDLE::default();
    let mut in_write = HANDLE::default();
    let mut out_read = HANDLE::default();
    let mut out_write = HANDLE::default();

    unsafe {
        CreatePipe(&mut in_read, &mut in_write, None, 0)
            .map_err(|e| format!("CreatePipe(in) failed: {e}"))?;
        if let Err(e) = CreatePipe(&mut out_read, &mut out_write, None, 0) {
            let _ = CloseHandle(in_read);
            let _ = CloseHandle(in_write);
            return Err(format!("CreatePipe(out) failed: {e}"));
        }
        let _ = SetHandleInformation(in_read, HANDLE_FLAG_INHERIT.0, HANDLE_FLAG_INHERIT);
        let _ = SetHandleInformation(out_write, HANDLE_FLAG_INHERIT.0, HANDLE_FLAG_INHERIT);
    }

    let _input_guard = Job(in_write);
    let mut file = unsafe { std::fs::File::from_raw_handle(out_read.0 as _) };
    let reader_thread = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let mut chunk = [0u8; 4096];
        while let Ok(n) = file.read(&mut chunk) {
            if n == 0 { break; }
            let keep = n.min(65537usize.saturating_sub(buf.len()));
            buf.extend_from_slice(&chunk[..keep]);
        }
        buf
    });

    let mut cmd_line_str = quote_arg(program.to_str().unwrap_or_default());
    let program_u16: Vec<u16> = program.as_os_str().encode_wide().chain(std::iter::once(0)).collect();
    for arg in args {
        cmd_line_str.push(' ');
        cmd_line_str.push_str(&quote_arg(arg));
    }
    let mut cmd_line_u16: Vec<u16> = cmd_line_str.encode_utf16().chain(std::iter::once(0)).collect();

    let cwd_u16: Option<Vec<u16>> = cwd.map(|p| p.as_os_str().encode_wide().chain(std::iter::once(0)).collect());

    let mut si = STARTUPINFOW::default();
    si.cb = std::mem::size_of::<STARTUPINFOW>() as u32;
    si.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
    si.wShowWindow = 0;
    si.hStdInput = in_read;
    si.hStdOutput = out_write;
    si.hStdError = out_write;

    let mut proc_info = PROCESS_INFORMATION::default();
    let env_u16 = environment_block(
        std::env::vars_os().map(|(k, v)| (k.to_string_lossy().into_owned(), v.to_string_lossy().into_owned())),
        NO_AUTO_UPDATE,
    );

    let spawn_res = unsafe {
        CreateProcessW(
            PCWSTR(program_u16.as_ptr()),
            PWSTR(cmd_line_u16.as_mut_ptr()),
            None,
            None,
            true,
            // agy opens CONIN$ to offer OAuth if silent authentication fails.
            DETACHED_PROCESS | CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT,
            Some(env_u16.as_ptr() as *const core::ffi::c_void),
            cwd_u16.as_ref().map_or(PCWSTR::null(), |v| PCWSTR(v.as_ptr())),
            &si,
            &mut proc_info,
        )
    };

    unsafe {
        let _ = CloseHandle(in_read);
        let _ = CloseHandle(out_write);
    }

    if let Err(e) = spawn_res {
        return Err(format!("CreateProcessW failed: {e}"));
    }

    if unsafe { AssignProcessToJobObject(job.0, proc_info.hProcess).is_err() } {
        unsafe {
            let _ = windows::Win32::System::Threading::TerminateProcess(proc_info.hProcess, 1);
            let _ = CloseHandle(proc_info.hThread);
            let _ = CloseHandle(proc_info.hProcess);
        }
        return Err("Cannot attach CLI process to job object".into());
    }

    let resumed = unsafe {
        let result = ResumeThread(proc_info.hThread);
        let _ = CloseHandle(proc_info.hThread);
        result != u32::MAX
    };
    let _process_guard = Job(proc_info.hProcess);
    if !resumed { drop(job); return Err("Cannot resume CLI process".into()); }

    let started = std::time::Instant::now();
    let mut exit_code = 0u32;
    let mut timed_out = false;

    loop {
        let wait = unsafe { WaitForSingleObject(proc_info.hProcess, 100) };
        if wait == WAIT_OBJECT_0 {
            let _ = unsafe { GetExitCodeProcess(proc_info.hProcess, &mut exit_code) };
            break;
        }
        if started.elapsed() >= timeout {
            timed_out = true;
            unsafe {
                let _ = TerminateJobObject(job.0, 1);
            }
            break;
        }
    }

    drop(job);

    let raw_bytes = reader_thread
        .join()
        .map_err(|_| "CLI output reader thread panicked".to_string())?;


    if timed_out {
        return Err("Antigravity CLI quota request timed out".into());
    }

    if exit_code != 0 {
        return Err(format!("Antigravity CLI failed with exit code {exit_code}"));
    }

    if raw_bytes.len() > 65536 {
        return Err("CLI quota output is too large".into());
    }

    let text = String::from_utf8_lossy(&raw_bytes);
    Ok(sanitize_terminal_output(&text))
}

#[cfg(not(windows))]
fn run_cmd_conpty(
    _program: &Path,
    _args: &[&str],
    _cwd: Option<&Path>,
    _timeout: Duration,
) -> Result<String, String> {
    Err("Antigravity CLI runner requires Windows".into())
}

/// Executes official `agy --print /usage` via native ConPTY.
pub fn read_quota() -> Result<Vec<LimitWindow>, String> {
    read_quota_with(&find_agy().ok_or("Antigravity CLI is not installed")?)
}

pub fn read_quota_with(agy: &Path) -> Result<Vec<LimitWindow>, String> {
    let dir = crate::config::config_path().with_file_name("quota-work");
    std::fs::create_dir_all(&dir).map_err(|e| format!("Cannot create CLI working directory: {e}"))?;
    if let Ok(json_out) = run_cmd_conpty(agy, &["usage", "--json"], Some(&dir), Duration::from_secs(30)) {
        if let Ok(windows) = parse_quota(&json_out) {
            return Ok(windows);
        }
    }
    let output = run_cmd_conpty(agy, &["--sandbox", "--print-timeout", "30s", "--print", "/usage"], Some(&dir), Duration::from_secs(70))?;
    parse_quota(&output)
}

pub fn read_login_email_with(agy: &Path) -> Option<String> {
    let dir = crate::config::config_path().with_file_name("quota-work");
    let _ = std::fs::create_dir_all(&dir);
    let output = run_cmd_conpty(agy, &["login", "--status"], Some(&dir), Duration::from_secs(15)).ok()?;
    parse_login_email(&output)
}

pub(crate) fn parse_login_email(output: &str) -> Option<String> {
    for line in output.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("Signed in as ") {
            let token = rest.split_whitespace().next()?;
            if token.contains('@') {
                return Some(token.trim_matches(|c: char| matches!(c, '(' | ')' | '.' | ',')).to_string());
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unknown_cli_lane_durations_are_not_guessed() {
        let windows = parse_quota("Quota:\nGemini Models Monthly Limit Remaining 90% 2026-10-12T01:47:23Z").unwrap();
        assert_eq!(windows[0].duration_ms, None);
    }


    #[test]
    fn agy_runs_with_its_auto_update_off_and_the_rest_of_the_environment_kept() {
        let vars = [("Path", "C:\\bin"), ("agy_cli_disable_auto_update", "0"), ("APPDATA", "C:\\a")]
            .map(|(k, v)| (k.to_string(), v.to_string()));
        let block = environment_block(vars, NO_AUTO_UPDATE);
        assert_eq!(block[block.len() - 2..], [0, 0]);
        let text = String::from_utf16(&block[..block.len() - 2]).unwrap();
        assert_eq!(text.split('\0').collect::<Vec<_>>(), ["AGY_CLI_DISABLE_AUTO_UPDATE=true", "APPDATA=C:\\a", "Path=C:\\bin"]);
    }

    #[test]
    fn the_bundled_copy_is_found_under_gemini_bin() {
        let home = std::env::temp_dir().join(format!("codenotch-agy-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        assert_eq!(bundled_agy_in(&home), None);
        let bin = home.join(".gemini").join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::write(bin.join("agy.exe"), "").unwrap();
        assert_eq!(bundled_agy_in(&home), Some(bin.join("agy.exe")));
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    #[ignore = "Runs Antigravity's own signed-in copy; opt in for integration verification"]
    fn live_bundled_quota() {
        let windows = read_quota_with(&bundled_agy().expect("bundled agy")).expect("bundled quota");
        for w in &windows {
            println!("{:?} / {}: used {:.2}", w.group, w.label, w.used);
        }
        assert!(!windows.is_empty());
    }

    #[test]
    fn quoted_paths_keep_backslashes() {
        assert_eq!(quote_arg(r"C:\Program Files\agy.exe"), r#""C:\Program Files\agy.exe""#);
        assert_eq!(quote_arg("path with space\\"), "\"path with space\\\\\"");
        assert_eq!(quote_arg("a\\\"b"), "\"a\\\\\\\"b\"");
    }

    #[test]
    #[ignore = "Runs the signed-in official CLI; opt in for integration verification"]
    fn live_quota() {
        let windows = read_quota().expect("official CLI quota");
        assert!(!windows.is_empty());
        println!("Official CLI returned {} quota windows", windows.len());
    }

    #[test]
    fn test_parse_quota_official_sample_and_errors() {
        let text = "Quota:\nGemini Models Weekly Limit Remaining 94% 2026-09-12T01:47:23Z\nGemini Models Five Hour Limit Remaining 78% 2026-09-10T06:12:31Z\nClaude and GPT models Weekly Limit Remaining 100% 2026-09-17T01:47:23Z\nClaude and GPT models Five Hour Limit Remaining 100% 2026-09-10T08:13:44Z";
        let windows = parse_quota(text).expect("valid sample quota");
        assert_eq!(windows.len(), 4);
        assert_eq!(windows.iter().map(|w| w.duration_ms).collect::<Vec<_>>(),
            [Some(crate::usage::FIVE_HOURS_MS), Some(crate::usage::SEVEN_DAYS_MS),
             Some(crate::usage::FIVE_HOURS_MS), Some(crate::usage::SEVEN_DAYS_MS)]);

        // Grouped by model and named by lane, 5-hour first, as the Mac card shows them
        assert_eq!(windows[0].id, "Gemini Models Five Hour Limit");
        assert_eq!(windows[0].label, "5-hour Limit");
        assert_eq!(windows[0].group.as_deref(), Some("Gemini Models"));
        assert!((windows[0].used - 0.22).abs() < 1e-5);
        assert!(windows[0].resets_at.is_some());

        assert_eq!(windows[1].id, "Gemini Models Weekly Limit");
        assert_eq!(windows[1].label, "Weekly Limit");
        assert_eq!(windows[1].group.as_deref(), Some("Gemini Models"));
        assert!((windows[1].used - 0.06).abs() < 1e-5);
        assert!(windows[1].resets_at.is_some());

        assert_eq!(windows[2].id, "Claude and GPT models Five Hour Limit");
        assert_eq!(windows[2].label, "5-hour Limit");
        assert_eq!(windows[2].group.as_deref(), Some("Claude and GPT models"));
        assert_eq!(windows[2].used, 0.0);
        assert!(windows[2].resets_at.is_some());

        assert_eq!(windows[3].id, "Claude and GPT models Weekly Limit");
        assert_eq!(windows[3].label, "Weekly Limit");
        assert_eq!(windows[3].group.as_deref(), Some("Claude and GPT models"));
        assert_eq!(windows[3].used, 0.0);
        assert!(windows[3].resets_at.is_some());

        let carbon_tsv = "Gemini Models\tWeekly Limit Remaining\t100%\t2026-10-31T21:02:20Z\nGemini Models\tFive Hour Limit Remaining\t100%\t2026-10-25T02:02:20Z\nClaude and GPT models\tWeekly Limit Remaining\t100%\t2026-10-31T22:31:55Z\nClaude and GPT models\tFive Hour Limit Remaining\t100%\t2026-10-25T03:31:55Z\nGemini 4 Carbon\tGemini 4 Carbon Weekly Limit\t64%\t2026-10-31T20:59:36Z\n";
        let carbon_windows = parse_quota(carbon_tsv).expect("valid Carbon TSV quota");
        assert_eq!(carbon_windows.len(), 5);
        assert_eq!(carbon_windows[4].id, "Claude and GPT models Carbon Weekly Limit");
        assert_eq!(carbon_windows[4].label, "Carbon");
        assert_eq!(carbon_windows[4].group.as_deref(), Some("Claude and GPT models"));
        assert!((carbon_windows[4].used - 0.36).abs() < 1e-5);
        assert_eq!(carbon_windows[4].duration_ms, Some(crate::usage::SEVEN_DAYS_MS));

        let empty_reset_tsv = "Gemini Models\tWeekly Limit Remaining\t62%\t2026-12-14T20:40:43Z\nGemini Models\tFive Hour Limit Remaining\t99%\t2026-12-13T01:22:12Z\nClaude and GPT models\tWeekly Limit Remaining\t100%\t\nClaude and GPT models\tFive Hour Limit Remaining\t100%\t\n";
        let empty_reset_windows = parse_quota(empty_reset_tsv).expect("valid TSV with empty reset times");
        assert_eq!(empty_reset_windows.len(), 4);
        assert!(empty_reset_windows[0].resets_at.is_some());
        assert_eq!(empty_reset_windows[2].resets_at, None);
        assert_eq!(empty_reset_windows[3].resets_at, None);

        let json_sample = r#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.62,"reset_time":"2026-12-14T20:40:43Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.99,"reset_time":"2026-12-13T01:22:12Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1}]}]}}}"#;
        let json_windows = parse_quota(json_sample).expect("valid JSON quota");
        assert_eq!(json_windows.len(), 4);
        assert_eq!(json_windows[0].id, "Gemini Models Five Hour Limit");
        assert!((json_windows[0].used - 0.01).abs() < 1e-5);
        assert_eq!(json_windows[2].resets_at, None);
        assert_eq!(parse_login_email("Signed in as alice@example.com (Google OAuth).").as_deref(), Some("alice@example.com"));

        let epoch_zero_tsv = "Gemini Models\tWeekly Limit Remaining\t97%\t2026-12-10T01:57:38Z\nGemini Models\tFive Hour Limit Remaining\t100%\t2026-12-06T01:47:26Z\nClaude and GPT models\tWeekly Limit Remaining\t100%\t1970-01-01T00:00:00Z\nClaude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z\n";
        let epoch_windows = parse_quota(epoch_zero_tsv).expect("epoch-zero reset time");
        assert_eq!(epoch_windows.len(), 4);
        assert!(epoch_windows[0].resets_at.is_some());
        assert!(epoch_windows[1].resets_at.is_some());
        assert_eq!(epoch_windows[2].resets_at, None);
        assert_eq!(epoch_windows[3].resets_at, None);

        for bad in [
            "",
            "authentication required",
            "Quota:\nunknown",
            &text.replace("94%", "101%"),
            &text.replace("94%", "-5%"),
            &text.replace("94%", "NaN%"),
            &text.replace("2026-09-12T01:47:23Z", "not-a-date"),
        ] {
            assert!(parse_quota(bad).is_err());
        }
    }

    #[test]
    fn test_parse_quota_cli_1_5_16_untouched_lanes_reset_at_epoch() {
        // agy 1.5.16, verbatim: lanes never used print the Unix epoch as their reset
        let text = "Gemini Models\tWeekly Limit Remaining\t97%\t2026-12-01T05:21:05Z\nGemini Models\tFive Hour Limit Remaining\t94%\t2026-11-24T19:31:45Z\nClaude and GPT models\tWeekly Limit Remaining\t100%\t1970-01-01T00:00:00Z\nClaude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z\n";
        let windows = parse_quota(text).expect("an untouched lane must not void the reading");
        assert_eq!(windows.len(), 4);
        assert_eq!(windows[0].id, "Gemini Models Five Hour Limit");
        assert!((windows[0].used - 0.06).abs() < 1e-5);
        assert!(windows[0].resets_at.is_some());
        assert!((windows[1].used - 0.03).abs() < 1e-5);
        assert!(windows[1].resets_at.is_some());
        assert_eq!(windows[2].resets_at, None);
        assert_eq!(windows[3].resets_at, None);
        assert_eq!(windows[3].used, 0.0);

        // The epoch is only "not started" on a full lane; on one in use it is still a bad reading
        let used = text.replacen("Claude and GPT models\tWeekly Limit Remaining\t100%", "Claude and GPT models\tWeekly Limit Remaining\t80%", 1);
        assert_eq!(parse_quota(&used).unwrap_err(), "Invalid quota reset time");
    }

    #[test]
    fn test_parse_quota_cli_1_5_23_disabled_lane() {
        // agy 1.5.23, verbatim: an unavailable lane prints `disabled` with no % and no reset
        let text = "Gemini Models\tWeekly Limit Remaining\t49%\t2026-12-08T15:15:59Z\nGemini Models\tFive Hour Limit Remaining\t95%\t2026-12-04T00:12:57Z\nClaude and GPT models\tWeekly Limit Remaining\t0%\t2026-12-04T10:53:09Z\nClaude and GPT models\tFive Hour Limit Remaining\tdisabled\t\n";
        let windows = parse_quota(text).expect("a disabled lane must not void the reading");
        assert_eq!(windows.len(), 3);
        assert_eq!(windows[0].id, "Gemini Models Five Hour Limit");
        assert!((windows[0].used - 0.05).abs() < 1e-5);
        assert_eq!(windows[1].id, "Gemini Models Weekly Limit");
        assert!((windows[1].used - 0.51).abs() < 1e-5);
        assert_eq!(windows[2].id, "Claude and GPT models Weekly Limit");
        assert_eq!(windows[2].used, 1.0);
        assert!(windows.iter().all(|w| w.resets_at.is_some()));

        // A row without % that does not say `disabled` is still a bad reading
        let bad = text.replace("disabled", "garbage");
        assert_eq!(parse_quota(&bad).unwrap_err(), "Invalid CLI quota row");
    }

    #[test]
    fn test_parse_quota_cli_1_2_16_local_reset_times() {
        // agy 1.2.16 under ConPTY prints the reset as local wall-clock time with a zone abbreviation
        let text = "Quota:\nGemini Models          Weekly Limit Remaining     95%   2026-10-10 22:31 AEDT\nGemini Models          Five Hour Limit Remaining  100%  2026-10-06 21:01 AEDT\nClaude and GPT models  Weekly Limit Remaining     37%   2026-10-11 01:09 AEDT\nClaude and GPT models  Five Hour Limit Remaining  100%  2026-10-06 21:01 AEDT";
        let windows = parse_quota(text).expect("CLI 1.2.16 quota");
        assert_eq!(windows.len(), 4);
        assert!(windows.iter().all(|w| w.resets_at.is_some()));
        assert!((windows[1].used - 0.05).abs() < 1e-5);
        assert!((windows[3].used - 0.63).abs() < 1e-5);
    }

    #[test]
    fn test_parse_quota_cli_1_3_0_numeric_zone_labels() {
        // agy 1.3.0 under ConPTY on a host in "SE Asia Standard Time", which has no abbreviation
        let text = "Quota:\nGemini Models          Weekly Limit Remaining     51%   2026-10-08 07:23 +07\nGemini Models          Five Hour Limit Remaining  79%   2026-10-07 12:49 +07\nClaude and GPT models  Weekly Limit Remaining     98%   2026-10-11 06:00 +07\nClaude and GPT models  Five Hour Limit Remaining  100%  2026-10-07 13:36 +07\n";
        let windows = parse_quota(text).expect("CLI 1.3.0 quota");
        assert_eq!(windows.len(), 4);
        assert_eq!(windows[0].id, "Gemini Models Five Hour Limit");
        assert!((windows[0].used - 0.21).abs() < 1e-5);
        let reset = |text| chrono::DateTime::parse_from_rfc3339(text).unwrap().timestamp_millis() as u64;
        assert_eq!(windows[0].resets_at, Some(reset("2026-10-07T05:49:00Z")));
        assert_eq!(windows[1].resets_at, Some(reset("2026-10-08T00:23:00Z")));
        assert_eq!(windows[2].resets_at, Some(reset("2026-10-07T06:36:00Z")));
        assert_eq!(windows[3].resets_at, Some(reset("2026-10-10T23:00:00Z")));
    }

    #[test]
    fn numeric_zone_label_is_the_offset_applied() {
        for (text, expected) in [
            ("2026-10-10 22:31 +07", "2026-10-10T15:31:00Z"),
            ("2026-10-10 22:31 -03", "2026-10-11T01:31:00Z"),
            ("2026-10-10 22:31 +0530", "2026-10-10T17:01:00Z"),
            ("2026-10-10 22:31 +0545", "2026-10-10T16:46:00Z"),
            ("2026-10-10 22:31 -0930", "2026-10-11T08:01:00Z"),
            ("2026-10-10 22:31 +1245", "2026-10-10T09:46:00Z"),
            ("2026-10-10 22:31 +14", "2026-10-10T08:31:00Z"),
            ("2026-10-10 22:31 +1400", "2026-10-10T08:31:00Z"),
            ("2026-10-10 22:31 +0700", "2026-10-10T15:31:00Z"),
            ("2026-10-10 22:31 +00", "2026-10-10T22:31:00Z"),
            ("2026-10-10 22:31 -00", "2026-10-10T22:31:00Z"),
        ] {
            // The host timezone plays no part, whatever it is.
            let actual = parse_reset_time_with(text, |_| panic!("numeric zone uses no local lookup")).unwrap();
            assert_eq!(actual, chrono::DateTime::parse_from_rfc3339(expected).unwrap().timestamp_millis(), "{text}");
        }
    }

    #[test]
    fn reset_time_preserves_explicit_utc_and_rfc3339_offsets() {
        let expected = chrono::DateTime::parse_from_rfc3339("2026-10-10T11:31:00Z")
            .unwrap().timestamp_millis();
        for text in [
            "2026-10-10T11:31:00Z",
            "2026-10-10T22:31:00+11:00",
            "2026-10-10 11:31 UTC",
            "2026-10-10 11:31 GMT",
            " 2026-10-10 11:31 Z ",
        ] {
            assert_eq!(parse_reset_time_with(text, |_| panic!("explicit zone uses no local lookup")).unwrap(), expected);
        }
    }

    #[test]
    fn localized_reset_uses_timezone_at_reset_date() {
        use chrono::{Datelike, FixedOffset, TimeZone};
        // Simulate a host whose reset dates cross the southern DST boundary.
        // No system timezone or process environment is changed by this test.
        for (text, expected) in [
            ("2026-10-03 22:31 AEST", "2026-10-03T12:31:00Z"),
            ("2026-10-10 22:31 AEDT", "2026-10-10T11:31:00Z"),
        ] {
            let actual = parse_reset_time_with(text, |local| {
                let hours = if local.day() < 4 { 10 } else { 11 };
                FixedOffset::east_opt(hours * 3600).unwrap().from_local_datetime(local)
            }).unwrap();
            assert_eq!(actual, chrono::DateTime::parse_from_rfc3339(expected).unwrap().timestamp_millis());
        }
        // CST has different meanings worldwide; the host is authoritative.
        let actual = parse_reset_time_with("2026-10-10 22:31 CST", |local| {
            FixedOffset::west_opt(6 * 3600).unwrap().from_local_datetime(local)
        }).unwrap();
        assert_eq!(actual, chrono::DateTime::parse_from_rfc3339("2026-10-11T04:31:00Z").unwrap().timestamp_millis());
    }

    #[test]
    fn localized_reset_rejects_malformed_text() {
        for bad in [
            "2026-10-10 9:31 AEDT",
            "2026-10-10 22:31",
            "2026-10-10 22:31 AEDT extra",
            "2026-10-10 22:31 +",
            "2026-10-10 22:31 +7",
            "2026-10-10 22:31 +070",
            "2026-10-10 22:31 +07:00",
            "2026-10-10 22:31 +070000",
            "2026-10-10 22:31 +0760",
            "2026-10-10 22:31 +15",
            "2026-10-10 22:31 +1401",
            "2026-10-10 22:31 -1459",
            "2026-10-10 22:31 +०७",
            "2026-10-10 22:31 -99",
            "2026-10-10 22:31 +0x",
            "2026-10-10 22:31 ++07",
            "2026-10-10 22:31 07",
            "2026-10-10 22:31 UTC+7",
            "2026-10-10 22:31 +07 extra",
            "not-a-date",
        ] {
            assert!(parse_reset_time_with(bad, |_| panic!("malformed text uses no local lookup")).is_err(), "{bad}");
        }
    }

    #[test]
    fn localized_reset_rejects_dst_gaps_and_overlaps() {
        use chrono::{FixedOffset, LocalResult, TimeZone};
        assert_eq!(
            parse_reset_time_with("2026-10-04 02:30 AEDT", |_| LocalResult::None).unwrap_err(),
            "Invalid local quota reset time"
        );
        let error = parse_reset_time_with("2026-04-05 02:30 AEST", |local| {
            let early = FixedOffset::east_opt(11 * 3600).unwrap().from_local_datetime(local).unwrap();
            let late = FixedOffset::east_opt(10 * 3600).unwrap().from_local_datetime(local).unwrap();
            LocalResult::Ambiguous(early, late)
        }).unwrap_err();
        assert_eq!(error, "Ambiguous local quota reset time");
    }

    #[test]
    fn test_sanitize_terminal_output() {
        let raw = "\x1b[?25h\x1b[32mQuota:\x1b[0m\r\nGemini Models Weekly Limit Remaining 94% 2026-09-12T01:47:23Z\r\n";
        let clean = sanitize_terminal_output(raw);
        assert_eq!(
            clean,
            "Quota:\nGemini Models Weekly Limit Remaining 94% 2026-09-12T01:47:23Z\n"
        );
        let parsed = parse_quota(&clean).expect("parsed sanitized quota");
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].label, "Weekly Limit");
    }

    #[test]
    fn test_missing_cli() {
        let temp = std::env::temp_dir().join(format!("codenotch-empty-test-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&temp);
        assert_eq!(find_agy_in(std::slice::from_ref(&temp)), None);
        let _ = std::fs::remove_dir_all(&temp);

        let non_existent = PathBuf::from(r"C:\non\existent\path\agy.exe");
        #[cfg(windows)]
        {
            let res = run_cmd_conpty(&non_existent, &["--print", "/usage"], None, Duration::from_secs(5));
            assert!(res.is_err());
        }
    }

    #[test]
    fn test_atomic_write_preserves_old_on_failure() {
        let dir = std::env::temp_dir().join(format!("codenotch-atomic-test-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let dest = dir.join("antigravity.json");

        assert!(atomic_write(&dest, b"initial quota data").is_ok());
        assert_eq!(std::fs::read_to_string(&dest).unwrap(), "initial quota data");

        assert!(atomic_write(&dest, b"updated quota data").is_ok());
        assert_eq!(std::fs::read_to_string(&dest).unwrap(), "updated quota data");

        let snap = UsageSnapshot {
            status: "ok".into(),
            windows: vec![LimitWindow {
                id: "gemini_weekly".into(),
                label: "Gemini · Weekly".into(),
                used: 0.06,
                resets_at: Some(1700000000000),
                duration_ms: Some(crate::usage::SEVEN_DAYS_MS),
                ..Default::default()
            }],
            fetched_at: 1700000000000,
            note: "via Antigravity CLI".into(),
            ..Default::default()
        };
        assert!(save_persisted_to(&dest, &snap).is_ok());
        let read_back = std::fs::read_to_string(&dest).unwrap();
        assert!(read_back.contains("Gemini · Weekly"));
        let restored: UsageSnapshot = serde_json::from_str(&read_back).unwrap();
        assert_eq!(restored.windows[0].duration_ms, Some(crate::usage::SEVEN_DAYS_MS));

        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            let lock = std::fs::OpenOptions::new()
                .read(true)
                .share_mode(0)
                .open(&dest)
                .unwrap();
            assert!(atomic_write(&dest, b"failing content").is_err());
            drop(lock);
        }
        assert_eq!(std::fs::read_to_string(&dest).unwrap(), read_back);

        let _ = std::fs::remove_file(&dest);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(windows)]
    #[test]
    fn quota_process_has_no_controlling_console() {
        let cmd = std::env::var_os("ComSpec")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(r"C:\Windows\System32\cmd.exe"));
        // The shell opens each redirection itself. Neither command reads or writes console input.
        let probe = "((cd . <CONIN$ && exit /b 1) & (cd . >CONIN$ && exit /b 1)) 2>NUL & echo no-console";
        let output = run_cmd_conpty(&cmd, &["/d", "/c", probe], None, Duration::from_secs(10))
            .expect("quota process must not be able to open CONIN$ for reading or writing");
        assert_eq!(output.trim(), "no-console");
    }

    #[cfg(windows)]
    #[test]
    fn test_bounded_runner_and_no_deadlock() {
        let cmd = std::env::var_os("ComSpec")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(r"C:\Windows\System32\cmd.exe"));
        if !cmd.is_file() {
            return;
        }

        let out = run_cmd_conpty(&cmd, &["/c", "echo hello from conpty"], None, Duration::from_secs(10))
            .expect("harmless echo command");
        assert!(out.contains("hello from conpty"));

        // Large output test: generate thousands of lines, verify no deadlock and bounded output
        let out_large = run_cmd_conpty(
            &cmd,
            &["/c", "for /L %i in (1,1,1000) do @echo 012345678901234567890123456789012345678901234567890123456789"],
            None,
            Duration::from_secs(15),
        )
        .expect("harmless large output command");
        assert!(!out_large.is_empty());
        assert!(out_large.len() <= 65536);
    }

    #[cfg(windows)]
    #[test]
    fn test_timeout_cleanup_terminates_process() {
        let cmd = std::env::var_os("ComSpec")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(r"C:\Windows\System32\cmd.exe"));
        if !cmd.is_file() {
            return;
        }

        let start = std::time::Instant::now();
        // Ping command runs for ~9 seconds; timeout is set to 400ms
        let res = run_cmd_conpty(
            &cmd,
            &["/c", "ping -n 10 127.0.0.1 >nul"],
            None,
            Duration::from_millis(400),
        );
        let elapsed = start.elapsed();
        assert!(res.is_err());
        assert!(res.unwrap_err().contains("timed out"));
        assert!(elapsed < Duration::from_secs(5));
    }
}
