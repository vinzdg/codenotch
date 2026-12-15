//! A short-lived, non-taskbar card beside the notch (or the taskbar strip, while it stands in for a
//! hidden notch), for any provider whose quota
//! window just renewed. It is a separate window so the user's "Hide" choice stays in force while an
//! alert can still be seen. Multiple alerts queued at once are shown one after another.

use crate::reset_watch::ResetEvent;
use crate::{config, glyphs, traymenu, AppState};
use serde::Serialize;
use std::collections::VecDeque;
use std::sync::{mpsc, Condvar, Mutex};
use std::time::Duration;
use tauri::{AppHandle, Emitter, Manager, WebviewUrl, WebviewWindowBuilder};

const LABEL: &str = "reset-alert";
const CARD_W: f64 = 280.0;
const CARD_H: f64 = 150.0;
/// Over and under its tail, the card sits this far in from each side of its window (reset-alert.html).
const CARD_SIDE: f64 = 17.0;
const SHOW_FOR: Duration = Duration::from_secs(6);
/// From showing the card's window to its sound: about when the card is actually on screen.
const SOUND_DELAY: Duration = Duration::from_millis(700);
/// Logical px the pill occupies at the notch window's near edge on an upright edge (`#pill` in
/// notch.html is 70 px wide); used as an approximation of its depth when the notch lies flat too,
/// since a flat pill's own height is not a fixed constant the way its width is.
const PILL_DEPTH: f64 = 70.0;
/// The folded pill (`#rest`, 10 px deep) plus a small gap: with Show on hover the notch rests at
/// this depth, so the card sits right against it instead of where the open pill would reach.
const REST_DEPTH: f64 = 16.0;

/// Whether the shown card hangs off the notch (rather than the taskbar strip), and what it was
/// placed with: the notch folding or opening under it moves it with the pill.
struct Placed {
    edge: String,
    density: f64,
    width: u32,
    height: u32,
    visible: bool,
}
static PLACED: Mutex<Option<Placed>> = Mutex::new(None);
/// The renewed provider's ring on the open notch, in physical px along its edge from the notch
/// window's start, as the notch page measures it: the card's tail points at it instead of the middle.
static ANCHOR: Mutex<Option<f64>> = Mutex::new(None);

/// Told to the notch page as a card comes and goes: which ring to point at and, after its first
/// moments, the token to dismiss it with when the pointer opens the hover card instead.
#[derive(Serialize, Clone)]
struct Shown {
    provider: String,
    token: u64,
}
/// Bumped by every move, so a glide still running gives way to the newer one.
static GLIDE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

#[derive(Default)]
struct QueueState {
    pending: VecDeque<QueuedAlert>,
    running: bool,
    dismissed: bool,
    active_token: u64,
}

struct QueuedAlert {
    event: ResetEvent,
    preview: bool,
}

#[derive(Default)]
pub struct AlertQueue {
    state: Mutex<QueueState>,
    changed: Condvar,
}

#[derive(Serialize)]
struct CardPayload {
    lang: String,
    edge: String,
    attached: bool,
    /// Beside the taskbar strip: what the tail aims at, in physical px from the card's left.
    tail_x: Option<f64>,
    glyph: glyphs::Glyph,
    token: u64,
    title: String,
    subtitle: String,
    status: String,
    next: String,
    dismiss_label: String,
}

pub fn enqueue(app: &AppHandle, event: ResetEvent) {
    let state = app.state::<AppState>();
    let config = state.cfg.lock().unwrap();
    if config.reset_notifications {
        enqueue_unchecked(app, event, false);
    }
}

fn enqueue_unchecked(app: &AppHandle, event: ResetEvent, preview: bool) {
    let queue = &app.state::<AppState>().reset_alerts;
    let mut state = queue.state.lock().unwrap();
    state.pending.push_back(QueuedAlert { event, preview });
    if state.running {
        return;
    }
    state.running = true;
    let app = app.clone();
    std::thread::spawn(move || run(app));
}

fn run(app: AppHandle) {
    loop {
        let (queued, token) = {
            let queue = &app.state::<AppState>().reset_alerts;
            let mut state = queue.state.lock().unwrap();
            let Some(queued) = state.pending.pop_front() else {
                state.running = false;
                state.active_token = 0;
                return;
            };
            state.active_token = state.active_token.wrapping_add(1).max(1);
            state.dismissed = false;
            (queued, state.active_token)
        };
        if let Err(err) = show(&app, queued.event, token) {
            crate::applog(&format!("reset card: {err}"));
            if queued.preview {
                let _ = app.emit_to("settings", "reset_alert_preview_error", err);
            }
            close(&app);
            continue;
        }
        let queue = &app.state::<AppState>().reset_alerts;
        let state = queue.state.lock().unwrap();
        let _ = queue
            .changed
            .wait_timeout_while(state, SHOW_FOR, |s| !s.dismissed);
        close(&app);
    }
}

fn show(app: &AppHandle, event: ResetEvent, token: u64) -> Result<(), String> {
    let app_for_main = app.clone();
    let (sender, receiver) = mpsc::sync_channel(1);
    app.run_on_main_thread(move || {
        let result = show_on_main(&app_for_main, event, token);
        let _ = sender.send(result);
    })
    .map_err(|e| e.to_string())?;
    receiver
        .recv_timeout(Duration::from_secs(15))
        .map_err(|e| e.to_string())?
}

/// The pill's on-screen rectangle, derived from the notch window's own measured size rather than
/// recomputed from the monitor's scale factor and the configured notch size independently: at a
/// fractional monitor scale (125 %, 150 %) `place_notch` already absorbed rounding an independent
/// calculation here would not reproduce, and the two windows would drift apart right where this
/// card's tail is meant to meet the pill. Also doubles as this card's own px-per-logical-unit density,
/// so the card is drawn at the same size the notch itself currently is (Small/Medium/Large, per-monitor
/// DPI, all already folded into the notch window's measured size).
fn notch_geometry(app: &AppHandle) -> Option<(i32, i32, i32, i32)> {
    let w = app.get_webview_window("notch")?;
    let pos = w.outer_position().ok()?;
    let size = w.outer_size().ok()?;
    Some((pos.x, pos.y, size.width as i32, size.height as i32))
}

fn show_on_main(app: &AppHandle, event: ResetEvent, token: u64) -> Result<(), String> {
    let screen = crate::target_screen(app).ok_or("no display available")?;
    let (edge, cfg_scale, visible, lang) = {
        let st = app.state::<AppState>();
        let cfg = st.cfg.lock().unwrap();
        (
            config::edge_or_right(&cfg.notch_edge),
            config::snap_scale(cfg.scale),
            cfg.notch_visible,
            crate::resolved_lang(&cfg.lang),
        )
    };
    let vertical = config::edge_is_vertical(&edge);
    let geometry = notch_geometry(app);
    *ANCHOR.lock().unwrap() = None;
    let provider = event.provider.clone();
    // The hidden notch window still sits at its old place on its edge, which is not where the user
    // looks once the taskbar strip stands in for it.
    let popup = if visible { None } else { crate::taskbar::popup_beside_strip(app, &event.provider, CARD_W, CARD_H, CARD_SIDE) };
    let density = match &popup {
        Some(p) => p.scale,
        None => geometry
            .map(|(_, _, w, h)| {
                let logical = if vertical { crate::NOTCH_W } else { crate::NOTCH_LONG };
                (if vertical { w } else { h }) as f64 / logical
            })
            .unwrap_or(screen.scale * cfg_scale),
    };

    let glyph = app
        .state::<AppState>()
        .glyphs
        .lock()
        .unwrap()
        .get(&event.provider)
        .cloned()
        .unwrap_or_default();
    let now = crate::now_ms();
    let provider_name = crate::provider_label(&event.provider);
    let window_label = traymenu::label(&event.window_label, &lang);
    let payload = CardPayload {
        lang: lang.clone(),
        edge: popup.as_ref().map_or_else(|| edge.clone(), |p| p.edge.to_string()),
        attached: popup.is_some() || visible,
        tail_x: popup.as_ref().map(|p| p.tail_x),
        glyph,
        token,
        title: format!("{provider_name} {}", word_renewed(&lang)),
        subtitle: format!("{window_label} {}", word_renewed(&lang)),
        status: format!("{} · {}%", word_quota_available(&lang), traymenu::pct(event.used_fraction)),
        next: event
            .next_reset_at
            .map(|at| traymenu::reset_text(at, now, &lang))
            .unwrap_or_default(),
        dismiss_label: word_dismiss(&lang).to_string(),
    };
    let json = serde_json::to_string(&payload).map_err(|e| e.to_string())?;
    let script = format!(
        "{};window.__RESET_ALERT__={json};",
        crate::theme_script(crate::resolved_theme(app))
    );
    // Two alerts close enough together that the first's close() had not yet run (a fast double
    // click on Preview, mainly) would otherwise fail `build` outright with "already exists".
    if let Some(stale) = app.get_webview_window(LABEL) {
        let _ = stale.destroy();
    }
    let window = WebviewWindowBuilder::new(app, LABEL, WebviewUrl::App("reset-alert.html".into()))
        .title("Codenotch")
        .inner_size(CARD_W, CARD_H)
        .decorations(false)
        .transparent(true)
        .shadow(false)
        .resizable(false)
        .always_on_top(true)
        .skip_taskbar(true)
        .visible(false)
        .focused(false)
        .theme(crate::theme_choice(app))
        .initialization_script(script)
        .build()
        .map_err(|e| e.to_string())?;

    let (ax, ay, aw, ah) = screen.area();
    let (width, height) = match &popup {
        Some(p) => (p.width, p.height),
        None => (
            ((CARD_W * density).round() as u32).min(aw.max(1) as u32),
            ((CARD_H * density).round() as u32).min(ah.max(1) as u32),
        ),
    };
    window
        .set_size(tauri::PhysicalSize::new(width, height))
        .map_err(|e| e.to_string())?;

    let (x, y) = match &popup {
        // Kept on the strip's own monitor, which need not be the one the notch is set to.
        Some(p) => (p.x, p.y),
        None => notch_spot(geometry, &edge, density, width, height, visible, (ax, ay, aw, ah)),
    };
    *PLACED.lock().unwrap() = popup.is_none().then(|| Placed { edge: edge.clone(), density, width, height, visible });
    window
        .set_position(tauri::PhysicalPosition::new(x, y))
        .map_err(|e| e.to_string())?;
    // Moving a freshly built window onto a monitor at a different scale than the one it was created
    // on can have Windows silently reconvert its physical size for the new monitor — the same quirk
    // `place_notch` works around at 125 %/150 %. Re-checked and, if needed, redone once, the same way.
    if window.outer_size().map(|s| (s.width, s.height) != (width, height)).unwrap_or(false) {
        let _ = window.set_size(tauri::PhysicalSize::new(width, height));
        let _ = window.set_position(tauri::PhysicalPosition::new(x, y));
    }
    window.show().map_err(|e| e.to_string())?;
    if popup.is_none() {
        let _ = app.emit_to("notch", "reset_card", Some(Shown { provider, token }));
    }

    let sound = {
        let st = app.state::<AppState>();
        let cfg = st.cfg.lock().unwrap();
        cfg.reset_notification_sound.then(|| (cfg.reset_sound.clone(), cfg.reset_sound_volume))
    };
    if let Some((sound, volume)) = sound {
        // The window shows before WebView2 has painted the card and its wobble has grown it in, so
        // a sound played now (Windows' beep included) came well ahead of it. Held back, it lands with it.
        std::thread::spawn(move || {
            std::thread::sleep(SOUND_DELAY);
            crate::sounds::play(&sound, volume);
        });
    }
    Ok(())
}

/// Where the card goes beside the notch: its tail on the middle of the pill, against the open pill
/// or, folded, against the small resting one.
fn notch_spot(
    geometry: Option<(i32, i32, i32, i32)>,
    edge: &str,
    density: f64,
    width: u32,
    height: u32,
    visible: bool,
    (ax, ay, aw, ah): (i32, i32, i32, i32),
) -> (i32, i32) {
    let (x, y) = match geometry {
        // Beside (or above/below) the pill's own measured rectangle, open or folded, not the screen
        // edge: a notch dragged along its edge, or a taskbar docked to it, can leave the pill short of flush.
        Some((nx, ny, nw, nh)) => {
            let depth = if crate::notch_folded() { REST_DEPTH } else { PILL_DEPTH };
            let pill = (depth * density).round() as i32;
            // Open, the tail (the middle of the card's window, reset-alert.html) meets the renewed
            // provider's own ring; folded, the rings are hidden and it meets the resting pill's middle.
            let anchor = if crate::notch_folded() { None } else { *ANCHOR.lock().unwrap() };
            let mid_y = anchor.map_or(ny + nh / 2, |a| ny + a.round() as i32);
            let mid_x = anchor.map_or(nx + nw / 2, |a| nx + a.round() as i32);
            match edge {
                "left" => (nx + pill, mid_y - height as i32 / 2),
                "top" => (mid_x - width as i32 / 2, ny + pill),
                "bottom" => (mid_x - width as i32 / 2, ny + nh - pill - height as i32),
                _ => (nx + nw - pill - width as i32, mid_y - height as i32 / 2),
            }
        }
        // The notch window could not be measured (very unlikely, since it exists from launch): fall
        // back to a plain clearance from the work area's own edge.
        None => {
            let inset = ((if visible { 100.0 } else { 8.0 }) * density).round() as i32;
            let along = |span: i32, len: i32| {
                ((span as f64 * 0.5 - len as f64 / 2.0).round() as i32).clamp(0, (span - len).max(0))
            };
            match edge {
                "left" => (ax + inset, ay + along(ah, height as i32)),
                "top" => (ax + along(aw, width as i32), ay + inset),
                "bottom" => (ax + along(aw, width as i32), ay + ah - height as i32 - inset),
                _ => (ax + aw - width as i32 - inset, ay + along(ah, height as i32)),
            }
        }
    };
    (x.clamp(ax, ax + aw - width as i32), y.clamp(ay, ay + ah - height as i32))
}

/// Where the notch page found the renewed provider's ring (None: not on the notch); the card glides there.
#[tauri::command]
pub fn reset_card_anchor(app: AppHandle, along: Option<f64>) {
    *ANCHOR.lock().unwrap() = along.filter(|a| a.is_finite() && *a >= 0.0);
    follow_notch(&app);
}

/// The notch folded or opened, or the ring was found, while a card hangs off it: it glides to match.
pub fn follow_notch(app: &AppHandle) {
    let Some(window) = app.get_webview_window(LABEL) else { return };
    let target = {
        let placed = PLACED.lock().unwrap();
        let Some(p) = placed.as_ref() else { return };
        let Some(screen) = crate::target_screen(app) else { return };
        notch_spot(notch_geometry(app), &p.edge, p.density, p.width, p.height, p.visible, screen.area())
    };
    let Ok(from) = window.outer_position() else { return };
    let turn = GLIDE.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
    let app = app.clone();
    std::thread::spawn(move || {
        const FRAMES: i32 = 14;
        for frame in 1..=FRAMES {
            std::thread::sleep(Duration::from_millis(16));
            if GLIDE.load(std::sync::atomic::Ordering::SeqCst) != turn { return; }
            // Ease-out cubic, the curve the hover card glides between rings on
            let t = 1.0 - (1.0 - frame as f64 / FRAMES as f64).powi(3);
            let x = from.x + ((target.0 - from.x) as f64 * t).round() as i32;
            let y = from.y + ((target.1 - from.y) as f64 * t).round() as i32;
            let handle = app.clone();
            let _ = app.run_on_main_thread(move || {
                if let Some(w) = handle.get_webview_window(LABEL) {
                    let _ = w.set_position(tauri::PhysicalPosition::new(x, y));
                }
            });
        }
    });
}

fn word_renewed(lang: &str) -> &'static str {
    match lang {
        "pt-BR" => "renovado",
        "es" => "se renovó",
        "ru" => "обновлён",
        "zh" => "已更新",
        "zh-Hant" => "已更新",
        "ja" => "更新されました",
        "uk" => "оновлено",
        "ko" => "갱신됨",
        _ => "renewed",
    }
}

fn word_quota_available(lang: &str) -> &'static str {
    match lang {
        "pt-BR" => "Cota disponível",
        "es" => "Cuota disponible",
        "ru" => "Лимит снова доступен",
        "zh" => "额度已恢复",
        "zh-Hant" => "額度已恢復",
        "ja" => "利用枠が回復しました",
        "uk" => "Ліміт знову доступний",
        "ko" => "할당량 사용 가능",
        _ => "Quota available",
    }
}

fn word_dismiss(lang: &str) -> &'static str {
    match lang {
        "pt-BR" => "Fechar",
        "es" => "Cerrar",
        "ru" => "Закрыть",
        "zh" => "关闭",
        "zh-Hant" => "關閉",
        "ja" => "閉じる",
        "uk" => "Закрити",
        "ko" => "닫기",
        _ => "Dismiss",
    }
}

/// How long reset-alert.html's exit (`body.leaving`) takes, with a frame to spare.
const LEAVE_FOR: Duration = Duration::from_millis(290);

fn close(app: &AppHandle) {
    // The card squashes away first, so it leaves the way it came in instead of vanishing
    let app_for_leave = app.clone();
    let (left_sender, left_receiver) = mpsc::sync_channel(1);
    if app
        .run_on_main_thread(move || {
            let shown = app_for_leave
                .get_webview_window(LABEL)
                .is_some_and(|w| w.eval("document.body.classList.add('leaving')").is_ok());
            let _ = left_sender.send(shown);
        })
        .is_ok()
        && left_receiver.recv_timeout(Duration::from_secs(15)) == Ok(true)
    {
        std::thread::sleep(LEAVE_FOR);
    }
    let app_for_main = app.clone();
    let (sender, receiver) = mpsc::sync_channel(1);
    if app
        .run_on_main_thread(move || {
            if let Some(window) = app_for_main.get_webview_window(LABEL) {
                let _ = window.destroy();
            }
            *PLACED.lock().unwrap() = None;
            *ANCHOR.lock().unwrap() = None;
            let _ = app_for_main.emit_to("notch", "reset_card", None::<Shown>);
            let _ = sender.send(());
        })
        .is_ok()
    {
        let _ = receiver.recv_timeout(Duration::from_secs(15));
    }
}

pub fn disable(app: &AppHandle) {
    let queue = &app.state::<AppState>().reset_alerts;
    let mut state = queue.state.lock().unwrap();
    state.pending.clear();
    state.dismissed = true;
    queue.changed.notify_all();
}

#[tauri::command]
pub fn dismiss_reset_alert(app: AppHandle, token: u64) {
    let queue = &app.state::<AppState>().reset_alerts;
    let mut state = queue.state.lock().unwrap();
    if state.active_token == token {
        state.dismissed = true;
        queue.changed.notify_all();
    }
}

#[tauri::command]
pub fn preview_reset_alert(app: AppHandle) -> Result<(), String> {
    if crate::target_screen(&app).is_none() {
        return Err("No display available for the reset card".into());
    }
    // One card at a time: a preview while one is up (or still on its way out) is the same preview,
    // and queueing more would only line up copies of it behind the one on screen
    if app.state::<AppState>().reset_alerts.state.lock().unwrap().running {
        return Ok(());
    }
    let now = crate::now_ms();
    enqueue_unchecked(
        &app,
        // Claude, as the Mac's preview (`previewUsageResetAlert`)
        ResetEvent {
            provider: "claude".into(),
            window_label: "5h limit".into(),
            used_fraction: 0.0,
            next_reset_at: Some(now + 300 * 60_000),
        },
        true,
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The word follows both the provider ("Claude") and the window ("Sesión actual"), so it cannot
    /// agree in gender with either: "se renovó" reads right after a noun of any gender, where
    /// "renovado" would not after "Sesión actual".
    #[test]
    fn spanish_renewal_reads_after_any_noun() {
        assert_eq!(word_renewed("es"), "se renovó");
        assert_eq!(word_quota_available("es"), "Cuota disponible");
        assert_eq!(word_dismiss("es"), "Cerrar");
    }
}
