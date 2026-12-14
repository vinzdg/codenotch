//! WorkBuddy session usage, read from the app's own SQLite store.
//!
//! Source: `~/.workbuddy/workbuddy.db`, table `session_usage(session_id, used, size, updated_at, credit_json)`.
//! The newest row is the session running now: `used` is the context the conversation occupies, `size` the
//! window it occupies, and `credit_json` maps each turn's id to the credits that turn was billed.
//!
//! Two windows, because the two numbers answer different questions:
//!   - `context` is a real share of a real limit — the window fills up and the conversation is compacted,
//!     so it is the only one of the two that can be drawn as a ring.
//!   - `credits` is what the session has spent so far. WorkBuddy publishes no daily ceiling to divide it
//!     by, so it is a bare amount (the card prints it; the ring keeps its track) rather than an invented
//!     percentage. A fabricated denominator would be exactly the kind of "made-up number" this app refuses.
//!
//! The store is read-only and opened `immutable=1` when the first attempt fails, the same way the Cursor
//! adapter reads its editor's database: WorkBuddy holds the file open while a turn is running, and a
//! reader that respects its locks would spend most of the poll outside the room.

use crate::usage::{LimitWindow, UsageSnapshot};
use crate::AppState;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter, Manager};

const POLL_SECS: u64 = 30;
static REFRESH: AtomicBool = AtomicBool::new(false);

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// `~/.workbuddy/workbuddy.db` — the store the app writes while it runs.
pub fn store_url() -> Option<PathBuf> {
    dirs::home_dir().map(|home| home.join(".workbuddy").join("workbuddy.db"))
}

fn store_path() -> PathBuf {
    crate::config::config_path().with_file_name("workbuddy-usage.json")
}

pub fn present() -> bool {
    store_url().is_some_and(|path| path.is_file())
}

pub fn load_persisted() -> UsageSnapshot {
    std::fs::read_to_string(store_path())
        .ok()
        .and_then(|text| serde_json::from_str::<UsageSnapshot>(&text).ok())
        .map(|mut snap| {
            if !snap.windows.is_empty() {
                snap.status = "stale".into();
            }
            snap
        })
        .unwrap_or_default()
}

pub fn request_refresh() {
    REFRESH.store(true, Ordering::Relaxed);
}

/// For doctor: says whether the store is there, and never prints a value from it
pub fn probe() -> String {
    match store_url() {
        Some(path) if path.is_file() => {
            format!("WorkBuddy: {} present (session_usage read-only)", path.display())
        }
        Some(path) => format!(
            "WorkBuddy: {} not found (WorkBuddy has never run on this account)",
            path.display()
        ),
        None => "WorkBuddy: no home directory to read ~/.workbuddy from".into(),
    }
}

// ---------------- SQLite, read only ----------------

/// mode=ro first, immutable=1 as the fallback (see the module doc)
fn open_ro(path: &Path) -> Option<rusqlite::Connection> {
    use rusqlite::OpenFlags;
    if !path.is_file() {
        return None;
    }
    if let Ok(c) = rusqlite::Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) {
        // Verify a read actually works: with the -shm missing, open can succeed and the first query fail
        if c.prepare("SELECT 1 FROM session_usage LIMIT 1").and_then(|mut s| s.query([]).map(|_| ())).is_ok() {
            return Some(c);
        }
    }
    let mut uri = String::from("file:///");
    uri.push_str(
        &path
            .to_string_lossy()
            .replace('\\', "/")
            .trim_start_matches('/')
            .replace('#', "%23")
            .replace('?', "%3F"),
    );
    uri.push_str("?immutable=1");
    rusqlite::Connection::open_with_flags(
        &uri,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()
}

/// The newest session row: (context used, window size, credits spent, session id)
fn newest_session(conn: &rusqlite::Connection) -> Option<(u64, u64, Option<f64>, String)> {
    conn.query_row(
        "SELECT session_id, used, size, credit_json FROM session_usage ORDER BY updated_at DESC LIMIT 1",
        [],
        |row| {
            let id: String = row.get(0)?;
            let used: i64 = row.get(1).unwrap_or(0);
            let size: i64 = row.get(2).unwrap_or(0);
            let credits: Option<String> = row.get(3).ok();
            Ok((
                used.max(0) as u64,
                size.max(0) as u64,
                credits.as_deref().and_then(credit_total),
                id,
            ))
        },
    )
    .ok()
}

/// Sums a `credit_json` map of turn id → credits. Anything unparsable reads as "no figure" rather
/// than as zero, so a store that changed shape goes quiet instead of reporting a confident 0.
fn credit_total(raw: &str) -> Option<f64> {
    let value: serde_json::Value = serde_json::from_str(raw).ok()?;
    let object = value.as_object()?;
    let mut total = 0.0f64;
    for entry in object.values() {
        total += entry.as_f64()?;
    }
    Some(total)
}

/// The two windows, from the three numbers. Split out from the read so the arithmetic is testable
/// without a database.
fn windows_from(used: u64, size: u64, credits: Option<f64>) -> Vec<LimitWindow> {
    let mut windows = Vec::new();
    if size > 0 {
        windows.push(LimitWindow {
            id: "context".into(),
            label: "Context window".into(),
            used: (used as f64 / size as f64).clamp(0.0, 1.0),
            ..Default::default()
        });
    }
    if let Some(total) = credits.filter(|c| c.is_finite() && *c >= 0.0) {
        windows.push(LimitWindow {
            id: "credits".into(),
            label: "Credits this session".into(),
            amount: Some(format!("{total:.2} cr")),
            ..Default::default()
        });
    }
    windows
}

fn read_once() -> UsageSnapshot {
    let mut snap = UsageSnapshot::default();
    let Some(path) = store_url() else {
        snap.status = "absent".into();
        return snap;
    };
    let Some(conn) = open_ro(&path) else {
        snap.status = if path.is_file() { "error".into() } else { "absent".into() };
        snap.note = if path.is_file() {
            "WorkBuddy's store could not be read".into()
        } else {
            String::new()
        };
        return snap;
    };
    let Some((used, size, credits, session)) = newest_session(&conn) else {
        snap.status = "none".into();
        snap.note = "WorkBuddy has not recorded a session yet".into();
        return snap;
    };
    let windows = windows_from(used, size, credits);
    if windows.is_empty() {
        snap.status = "none".into();
        snap.note = "WorkBuddy recorded no context window for this session".into();
        return snap;
    }
    let short: String = session.chars().take(8).collect();
    snap.status = "ok".into();
    snap.note = format!("session {short}");
    snap.windows = windows;
    snap.fetched_at = now_ms();
    snap
}

fn broadcast(app: &AppHandle, mut snap: UsageSnapshot) {
    let state = app.state::<AppState>();
    let mut previous = state.workbuddy.lock().unwrap();
    // A store that is mid-write is not an empty session: keep the last reading rather than blank the ring
    if snap.windows.is_empty()
        && !previous.windows.is_empty()
        && snap.status != "absent"
        && snap.status != "none"
    {
        snap.windows = previous.windows.clone();
        snap.fetched_at = previous.fetched_at;
    }
    *previous = snap.clone();
    drop(previous);
    if let Ok(text) = serde_json::to_string_pretty(&snap) {
        let _ = std::fs::write(store_path(), text);
    }
    let _ = app.emit("workbuddy", &snap);
    crate::tray::refresh_menu(app);
}

pub fn start(app: AppHandle) {
    std::thread::spawn(move || loop {
        broadcast(&app, read_once());
        for _ in 0..POLL_SECS {
            if REFRESH.swap(false, Ordering::Relaxed) {
                break;
            }
            std::thread::sleep(Duration::from_secs(1));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn context_is_the_ring_and_credits_are_an_amount() {
        let windows = windows_from(108_535, 1_000_000, Some(14.31));
        assert_eq!(windows.iter().map(|w| w.id.as_str()).collect::<Vec<_>>(), ["context", "credits"]);
        assert!((windows[0].used - 0.108535).abs() < 1e-9);
        assert!(windows[0].metered(), "the context window is a share of a published limit");
        assert!(!windows[1].metered(), "credits have no denominator, so they draw no arc");
        assert_eq!(windows[1].amount.as_deref(), Some("14.31 cr"));
    }

    #[test]
    fn a_missing_window_size_invents_no_percentage() {
        let windows = windows_from(108_535, 0, Some(2.0));
        assert_eq!(windows.iter().map(|w| w.id.as_str()).collect::<Vec<_>>(), ["credits"]);
    }

    #[test]
    fn a_full_window_is_clamped() {
        let windows = windows_from(2_000_000, 1_000_000, None);
        assert_eq!(windows[0].used, 1.0);
        assert_eq!(windows.len(), 1, "no credits means no credits row");
    }

    #[test]
    fn credits_sum_every_turn() {
        let total = credit_total(r#"{"a":2.22,"b":7.82,"c":2.03,"d":2.24}"#).unwrap();
        assert!((total - 14.31).abs() < 1e-9, "four turns add up: {total}");
        assert_eq!(credit_total(r#"{}"#), Some(0.0));
        assert_eq!(credit_total(""), None, "an unreadable map is not a zero");
        assert_eq!(credit_total(r#"{"a":"two"}"#), None, "nor is a stringly-typed total");
    }
}
