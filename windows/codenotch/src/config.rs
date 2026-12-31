use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::PathBuf;

/// The Mac's notch sizes, as multiples of the designed size: Small, Medium, Large.
pub const SIZES: [f64; 3] = [0.8, 1.0, 1.25];

/// The nearest of `SIZES`, so a scale saved by the old 40–100 % slider still lands on a size that
/// exists. 0.9, halfway between Small and Medium, counts as Medium.
pub fn snap_scale(scale: f64) -> f64 {
    if scale < 0.9 {
        SIZES[0]
    } else if scale < 1.125 || !scale.is_finite() {
        SIZES[1]
    } else {
        SIZES[2]
    }
}

/// One ring on the notch: which provider. (A `window` key from older builds is ignored.)
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TraySlot {
    pub provider: String,
}

/// The providers the user has switched on, out of those with something to report, in `present`'s
/// order: the notch's own rule (`providers()` in notch.html), so the tray menu and the notch never
/// disagree. An empty choice means every provider, and so does a choice that matches none of
/// `present`, rather than a menu with nothing in it.
pub fn shown_providers<'a>(present: &[&'a str], slots: &[TraySlot]) -> Vec<&'a str> {
    let picked: Vec<&str> = present
        .iter()
        .copied()
        .filter(|id| slots.iter().any(|s| s.provider == *id))
        .collect();
    if picked.is_empty() { present.to_vec() } else { picked }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClaudeProfileConfig {
    pub id: String,
    /// No longer read: accounts are named from their sign-in, as on the Mac. Still written, with
    /// that name, because 1.24.0 needs it to load the file, shows it, and won't save a blank one.
    #[serde(default)]
    pub name: String,
    #[serde(default = "yes")]
    pub enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AntigravityProfileConfig {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub address: Option<String>,
    #[serde(default = "yes")]
    pub enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Config {
    #[serde(default)]
    pub claude_profiles: Vec<ClaudeProfileConfig>,
    #[serde(default)]
    pub antigravity_profiles: Vec<AntigravityProfileConfig>,
    /// Explicit account switches, keyed by item id. Only the original Codex home defaults on.
    #[serde(default)]
    pub codex_profiles: BTreeMap<String, bool>,
    /// off | left | right; an owned child window on the primary Windows taskbar.
    #[serde(default = "default_taskbar_mode")]
    pub taskbar_mode: String,
    #[serde(default = "default_port")]
    pub port: u16,
    /// "auto" | "zh" | "zh-Hant" | "en" | "ja" | "ko" | "pt-BR" | "ru" | "uk" | "es"
    #[serde(default = "default_lang")]
    pub lang: String,
    #[serde(default)]
    pub bar_x: Option<i32>,
    #[serde(default)]
    pub bar_y: Option<i32>,
    /// Logical width of the bar (wheel-adjustable, 220-520); None = default 360
    #[serde(default)]
    pub bar_w: Option<u32>,
    /// Allow dragging + wheel resizing (tray toggle, off by default to prevent accidental drags)
    #[serde(default)]
    pub drag_enabled: bool,
    /// The one position every edge used to share, read once so `load` can hand it to the edge the
    /// notch is on and never written again. `notch_along` replaces it.
    #[serde(default = "default_notch_y", skip_serializing)]
    pub notch_y: f64,
    /// Where along each edge the notch sits: the window centre as a fraction of that edge's span in
    /// the work area, 0 = top/left, 1 = bottom/right, 0.5 = centred (the default for an edge with
    /// no entry). One per edge, as the Mac keeps one offset per edge: sliding it along the right
    /// edge should not also move it on the top.
    #[serde(default)]
    pub notch_along: BTreeMap<String, f64>,
    /// Which screen edge the notch is pinned to: "right" (the default), "left", "top" or "bottom".
    #[serde(default = "default_notch_edge")]
    pub notch_edge: String,
    /// Which monitor the notch lives on, by the system's device name (`\\.\DISPLAY2`). None, or a
    /// name no longer attached, means the primary monitor — so unplugging a screen cannot strand it.
    #[serde(default)]
    pub notch_monitor: Option<String>,
    /// Notch size as a multiple of the designed size, one of `SIZES`. The whole notch scales: the
    /// window grows and its WebView zooms, so the rings, text and hover card keep their proportions.
    #[serde(default = "default_scale")]
    pub scale: f64,
    /// Which limit the main ring and its figure read where a provider has both: "5h" or "weekly".
    #[serde(default = "default_headline_limit")]
    pub headline_limit: String,
    /// Where the weekly limit gets a ring of its own: "off", "inside" or "outside".
    #[serde(default = "default_weekly_ring")]
    pub weekly_ring: String,
    /// true = the weekly ring's track and its own arc are drawn in small dashes rather than a
    /// solid line, as the Mac's "Dashed weekly ring" switch does. Only means anything while
    /// `weekly_ring` is not "off". Off by default: an extra visual change nobody asked for.
    #[serde(default)]
    pub weekly_ring_dashed: bool,
    /// false = no arc inside the rings while an agent works or waits (#639). The card still lists
    /// what is running.
    #[serde(default = "yes")]
    pub show_activity: bool,
    /// true = the Claude and Codex cards add what the last 30 days would have cost at API prices
    /// (`costs.rs`). Off by default: it reads every session log and fetches a price list once a day.
    #[serde(default)]
    pub show_costs: bool,
    /// How a usage ring changes colour: "hard_step" or "ramp".
    #[serde(default = "default_color_transition")]
    pub color_transition: String,
    /// Where a ring turns from Ample to Watch, as a fraction of the limit. The Mac's own default.
    #[serde(default = "default_watch_limit")]
    pub watch_limit: f64,
    /// Where a ring turns from Watch to Critical, as a fraction of the limit. Kept above
    /// `watch_limit` by `clamp_watch_limit`/`clamp_critical_limit`, the same order the Mac's own
    /// `didSet` pair enforces.
    #[serde(default = "default_critical_limit")]
    pub critical_limit: f64,
    /// Which appearance the pages draw in: "system", "light" or "dark".
    #[serde(
        default = "default_theme",
        deserialize_with = "deserialize_theme_or_system"
    )]
    pub theme: String,
    /// Which providers the notch itself shows, in order. Empty means every provider that has
    /// something to report — the original behaviour, and the default. Superseded by `notch_slots`,
    /// kept so an existing config migrates cleanly.
    #[serde(default)]
    pub notch_providers: Vec<String>,
    /// Which providers get a ring on the notch, in order. An empty list means every provider.
    #[serde(default)]
    pub notch_slots: Vec<TraySlot>,
    /// Antigravity's lane on the ring, as the Mac app's "Notch reads": "automatic", "5h" or "weekly"
    #[serde(default = "default_antigravity_limit")]
    pub antigravity_limit: String,
    /// The model family that choice looks at, as the Mac app's "Model data": "gemini" or "3p"
    #[serde(default = "default_antigravity_model")]
    pub antigravity_model: String,
    #[serde(default = "default_deepseek_display")]
    pub deepseek_display: String,
    /// One-shot migration flag: a config saved before the GLM ring existed gets GLM added to the
    /// notch once; an explicit later un-tick is respected and never overridden.
    #[serde(default)]
    pub glm_notch_fixed: bool,
    /// The same one-shot migration for the OpenCode ring.
    #[serde(default)]
    pub opencode_notch_fixed: bool,
    /// Add Command Code to a previously saved notch selection once.
    #[serde(default)]
    pub commandcode_notch_fixed: bool,
    /// The same one-shot migration for the GitHub Copilot ring.
    #[serde(default)]
    pub copilot_notch_fixed: bool,
    /// The same one-shot migration for the Qoder ring.
    #[serde(default)]
    pub qoder_notch_fixed: bool,
    /// Add Mistral to a previously saved notch selection once when a credential is present.
    #[serde(default)]
    pub mistral_notch_fixed: bool,
    /// Add WorkBuddy to a previously saved notch selection once, when its session store is present.
    #[serde(default)]
    pub workbuddy_notch_fixed: bool,
    /// false = the pill is kept off the screen edge entirely; the tray icon is then the only way in
    #[serde(default = "yes")]
    pub notch_visible: bool,
    /// true = the Mac's Show on hover: the notch rests as a small pill at the edge and opens when the
    /// pointer reaches it. Only means anything while `notch_visible` is true. The Mac's default, and a
    /// fresh install's; a config written before this existed keeps the always-open notch it had (see
    /// `load`), so nobody's notch starts folding on an update.
    #[serde(default = "yes")]
    pub notch_on_hover: bool,
    /// false = the tray icon is hidden. Refused while the notch is also hidden, because that would
    /// leave the app running with no way to reach it.
    #[serde(default = "yes")]
    pub tray_visible: bool,
    /// Show a temporary card when any provider (Claude, Codex, Cursor, …) renews a used quota window.
    #[serde(default = "yes")]
    pub reset_notifications: bool,
    /// false = the reset card above appears silently, with no notification sound.
    #[serde(default = "yes")]
    pub reset_notification_sound: bool,
    /// Which sound: "windows" (the system beep) or one of Codenotch's own, "1" to "7" (sounds.rs).
    #[serde(default = "default_reset_sound")]
    pub reset_sound: String,
    /// The volume of Codenotch's own sounds, 25 to 100 (%); the Windows beep follows the system.
    #[serde(default = "default_reset_volume")]
    pub reset_sound_volume: u8,
    /// Settings > Accounts marks a switched-off app found on this PC with a green dot.
    #[serde(default = "yes")]
    pub installed_dot: bool,
    /// true = the folded pill follows what is behind it, which means reading the screen beside it
    /// (backdrop.rs). Opt-in for that reason; off, the pill takes Theme's colour.
    #[serde(default)]
    pub adaptive_pill: bool,
    /// true = the notch folds to its pill while a full-screen app is in front on its screen, as the
    /// Mac's does, and hovering it still opens it. Off, it stays as Show has it.
    #[serde(default = "yes")]
    pub fold_for_full_screen: bool,
    /// true = the figure under each ring reads what is left rather than what is spent, as the
    /// Mac's Appearance toggle. Off by default: used is what the notch has always drawn. The
    /// rings themselves still sweep by what is spent either way.
    #[serde(default)]
    pub notch_shows_remaining: bool,
    /// true = the card adds how far a timed window is ahead of its clock ("12% deficit"), as the
    /// Mac's usage pace setting. Off by default, as on the Mac.
    #[serde(default)]
    pub show_usage_pace: bool,
    #[serde(default = "default_antialias")]
    pub antialias: String,
    #[serde(default = "default_antialias_border")]
    pub antialias_border: String,
    #[serde(default = "default_antialias_internal")]
    pub antialias_internal: String,
    #[serde(default = "default_border_thickness")]
    pub border_thickness: f64,
    #[serde(default = "default_border_color")]
    pub border_color: String,
    #[serde(default = "default_border_opacity")]
    pub border_opacity: f64,
    #[serde(default = "yes")]
    pub require_event_token: bool,
}

fn default_taskbar_mode() -> String { "off".into() }

fn default_notch_y() -> f64 {
    0.5
}
fn default_notch_edge() -> String {
    "right".into()
}

/// The four edges, in the order Settings lists them.
pub const EDGES: [&str; 4] = ["left", "right", "top", "bottom"];

/// An unreadable edge means the right-hand one, the layout every earlier build used.
pub fn edge_or_right(value: &str) -> String {
    if EDGES.contains(&value) {
        value.to_string()
    } else {
        "right".into()
    }
}

/// True for the edges the notch stands upright on (the pill is a column); false for top and bottom,
/// where it lies flat (the pill is a row) and the window's width and height swap.
pub fn edge_is_vertical(edge: &str) -> bool {
    matches!(edge, "left" | "right")
}

/// Show on hover is the default for a fresh install, as on the Mac, but a config saved before the
/// setting existed was saved by a notch that was always open, and it stays that way: its owner never
/// chose a folding notch, so an update is not where they should meet one.
fn keep_open_on_upgrade(cfg: &mut Config, raw: Option<&str>) {
    let saved_without_it = raw
        .and_then(|t| serde_json::from_str::<serde_json::Value>(t).ok())
        .is_some_and(|v| v.get("notch_on_hover").is_none());
    if saved_without_it {
        cfg.notch_on_hover = false;
    }
}

/// Migration: the one position every edge used to share becomes the position for the edge the notch
/// was on, so an existing config keeps its place; the other edges start centred. `notch_y` is never
/// written back, so this runs once and a later `load` finds `notch_along` already filled in.
fn carry_shared_position(cfg: &mut Config) {
    if cfg.notch_along.is_empty() && (cfg.notch_y - 0.5).abs() > f64::EPSILON {
        let edge = edge_or_right(&cfg.notch_edge);
        let along = cfg.notch_y;
        cfg.set_along(&edge, along);
    }
}

impl Config {
    /// Where the notch sits along `edge`: centred until it has been slid somewhere on that edge.
    pub fn along(&self, edge: &str) -> f64 {
        self.notch_along.get(edge).copied().unwrap_or(0.5).clamp(0.0, 1.0)
    }
    pub fn set_along(&mut self, edge: &str, along: f64) {
        self.notch_along.insert(edge.to_string(), along.clamp(0.0, 1.0));
    }
}

fn default_scale() -> f64 {
    1.0
}
fn default_headline_limit() -> String {
    "5h".into()
}
fn default_weekly_ring() -> String {
    "off".into()
}
fn default_color_transition() -> String {
    "hard_step".into()
}
pub fn default_watch_limit() -> f64 {
    0.5
}
pub fn default_critical_limit() -> f64 {
    0.7
}

/// Keeps `watch_limit` at least 0.01 below `critical_limit`, the same range the Mac's own slider
/// (0.01...0.99, tightened against the sibling) allows.
pub fn clamp_watch_limit(watch: f64, critical: f64) -> f64 {
    watch.clamp(0.01, (critical - 0.01).max(0.01))
}

/// Keeps `critical_limit` at least 0.01 above `watch_limit`, mirroring `clamp_watch_limit`.
pub fn clamp_critical_limit(critical: f64, watch: f64) -> f64 {
    critical.clamp((watch + 0.01).min(1.0), 1.0)
}
fn default_theme() -> String {
    "system".into()
}

/// An unreadable value follows Windows, which is what someone who never opened this row gets.
pub fn theme_or_system(value: &str) -> String {
    match value {
        "light" | "dark" => value.to_string(),
        _ => default_theme(),
    }
}

/// A malformed theme must not leave the JSON parser mid-value and discard the user's other choices.
fn deserialize_theme_or_system<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Ok(Option::<serde_json::Value>::deserialize(deserializer)
        .ok()
        .flatten()
        .and_then(|value| value.as_str().map(theme_or_system))
        .unwrap_or_else(default_theme))
}

/// The shorter limit leads unless the week was asked for by name.
pub fn headline_limit_or_5h(value: &str) -> String {
    match value {
        "weekly" => value.to_string(),
        _ => default_headline_limit(),
    }
}

/// A second arc changes how every reading looks, so an unreadable value means off rather than a
/// guess at what was meant.
pub fn weekly_ring_or_off(value: &str) -> String {
    match value {
        "inside" | "outside" => value.to_string(),
        _ => default_weekly_ring(),
    }
}

/// A new colour blend is opt-in, so an unknown value keeps the existing hard steps.
pub fn color_transition_or_step(value: &str) -> String {
    match value {
        "ramp" => value.to_string(),
        _ => default_color_transition(),
    }
}
fn default_reset_sound() -> String {
    crate::sounds::DEFAULT.to_string()
}

fn default_reset_volume() -> u8 {
    80
}

fn yes() -> bool {
    true
}
fn default_antigravity_limit() -> String {
    "automatic".into()
}
fn default_antigravity_model() -> String {
    "gemini".into()
}
pub fn default_deepseek_display() -> String {
    "remaining".into()
}
pub fn deepseek_display_or_default(value: &str) -> String {
    match value {
        "spent" | "remaining" | "compact" => value.to_string(),
        _ => default_deepseek_display(),
    }
}

pub fn default_antialias() -> String {
    "ssaa".into()
}
#[allow(dead_code)]
pub fn antialias_or_default(value: &str) -> String {
    antialias_border_or_default(value)
}
pub fn default_antialias_border() -> String {
    "ssaa".into()
}
pub fn antialias_border_or_default(value: &str) -> String {
    match value {
        "off" | "subpixel" | "vector" | "ssaa" | "ssaa8x" | "ultra" => value.to_string(),
        _ => default_antialias_border(),
    }
}
pub fn default_antialias_internal() -> String {
    "ssaa".into()
}
pub fn antialias_internal_or_default(value: &str) -> String {
    match value {
        "off" | "subpixel" | "ssaa" | "ssaa8x" | "ultra" => value.to_string(),
        _ => default_antialias_internal(),
    }
}
pub fn default_border_thickness() -> f64 {
    2.5
}
pub fn clamp_border_thickness(value: f64) -> f64 {
    if value.is_finite() {
        (value.clamp(0.0, 3.0) * 20.0).round() / 20.0
    } else {
        default_border_thickness()
    }
}
pub fn default_border_color() -> String {
    "#ffffff".into()
}
pub fn border_color_or_default(value: &str) -> String {
    let s = value.trim();
    if s.len() == 7 && s.starts_with('#') && s[1..].chars().all(|c| c.is_ascii_hexdigit()) {
        s.to_lowercase()
    } else {
        default_border_color()
    }
}
pub fn default_border_opacity() -> f64 {
    0.15
}
pub fn clamp_border_opacity(value: f64) -> f64 {
    if value.is_finite() {
        (value.clamp(0.0, 1.0) * 100.0).round() / 100.0
    } else {
        default_border_opacity()
    }
}

fn default_port() -> u16 {
    48666
}
fn default_lang() -> String {
    "auto".into()
}

impl Default for Config {
    fn default() -> Self {
        Self {
            claude_profiles: Vec::new(),
            antigravity_profiles: Vec::new(),
            codex_profiles: BTreeMap::new(),
            taskbar_mode: default_taskbar_mode(),
            port: default_port(),
            lang: default_lang(),
            bar_x: None,
            bar_y: None,
            bar_w: None,
            drag_enabled: false,
            notch_y: default_notch_y(),
            notch_along: BTreeMap::new(),
            notch_edge: default_notch_edge(),
            notch_monitor: None,
            scale: default_scale(),
            headline_limit: default_headline_limit(),
            weekly_ring: default_weekly_ring(),
            weekly_ring_dashed: false,
            show_activity: true,
            show_costs: false,
            color_transition: default_color_transition(),
            watch_limit: default_watch_limit(),
            critical_limit: default_critical_limit(),
            theme: default_theme(),
            notch_providers: Vec::new(), // empty = show them all
            notch_slots: Vec::new(),     // filled in by load(), from notch_providers
            antigravity_limit: default_antigravity_limit(),
            antigravity_model: default_antigravity_model(),
            deepseek_display: default_deepseek_display(),
            glm_notch_fixed: true, // a fresh install picks from the full list already
            opencode_notch_fixed: true,
            commandcode_notch_fixed: true,
            copilot_notch_fixed: true,
            qoder_notch_fixed: true,
            mistral_notch_fixed: true,
            workbuddy_notch_fixed: true,
            notch_visible: true,
            notch_on_hover: true,
            tray_visible: true,
            reset_notifications: true,
            reset_notification_sound: true,
            reset_sound: default_reset_sound(),
            reset_sound_volume: default_reset_volume(),
            installed_dot: true,
            adaptive_pill: false,
            fold_for_full_screen: true,
            notch_shows_remaining: false,
            show_usage_pace: false,
            antialias: default_antialias(),
            antialias_border: default_antialias_border(),
            antialias_internal: default_antialias_internal(),
            border_thickness: default_border_thickness(),
            border_color: default_border_color(),
            border_opacity: default_border_opacity(),
            require_event_token: true,
        }
    }
}

pub fn config_path() -> PathBuf {
    dirs::config_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("codenotch")
        .join("config.json")
}

/// A byte-order mark is not JSON. PowerShell 5's `Set-Content -Encoding UTF8` and Notepad's "UTF-8
/// with BOM" both write one, and serde_json takes it for a stray character, so a file edited that way
/// lost every setting in it — and the migrations below, which read the same text, misread it too.
fn without_bom(text: String) -> String {
    match text.strip_prefix('\u{feff}') {
        Some(rest) => rest.to_string(),
        None => text,
    }
}

/// A file that does not parse runs on the defaults, and the first thing saved would write them over
/// it. So the owner's file is copied out of the way first, and run.log says why — before this a single
/// hand-edit typo reset everything without a word. File names only in the log line: run.log is what
/// gets pasted into issues.
fn set_aside(path: &std::path::Path, err: &serde_json::Error) {
    let kept = path.with_file_name("config.unreadable.json");
    let note = match std::fs::copy(path, &kept) {
        Ok(_) => "the file is kept as config.unreadable.json".to_string(),
        Err(e) => format!("could not keep a copy ({e})"),
    };
    crate::applog(&format!("config: config.json could not be read ({err}), running on defaults; {note}"));
}

pub fn load() -> Config {
    let path = config_path();
    let raw = std::fs::read_to_string(&path).ok().map(without_bom);
    let mut cfg: Config = match raw.as_deref().map(serde_json::from_str::<Config>) {
        Some(Ok(cfg)) => cfg,
        Some(Err(e)) => {
            set_aside(&path, &e);
            Config::default()
        }
        None => Config::default(),
    };
    keep_open_on_upgrade(&mut cfg, raw.as_deref());

    // Migration: before slots existed the notch was a plain provider list, one ring each. That is
    // exactly a list of slots, so nobody's choice is lost and nobody has to reconfigure anything.
    if cfg.notch_slots.is_empty() {
        cfg.notch_slots = cfg
            .notch_providers
            .iter()
            .map(|p| TraySlot { provider: p.clone() })
            .collect();
    }

    carry_shared_position(&mut cfg);
    // A selection saved before GLM existed gets the GLM ring back exactly once.
    migrate_glm_notch(&mut cfg, &raw);
    // Likewise for OpenCode.
    migrate_opencode_notch(&mut cfg, &raw);
    migrate_commandcode_notch(&mut cfg, &raw);
    // And for GitHub Copilot.
    migrate_copilot_notch(&mut cfg, &raw);
    // And for Qoder.
    migrate_qoder_notch(&mut cfg, &raw);
    // And for Mistral, only when a credential is already present.
    migrate_mistral_notch(&mut cfg, &raw);
    // And for WorkBuddy, only when it has already run on this account.
    migrate_workbuddy_notch(&mut cfg, &raw);

    // Both hidden would leave the app unreachable: no pill, no tray icon, no way to open settings.
    if !cfg.notch_visible && !cfg.tray_visible {
        cfg.tray_visible = true;
    }

    // The old slider's 40–100 %, or a hand-edited file, lands on one of the three sizes
    cfg.scale = snap_scale(cfg.scale);
    cfg.headline_limit = headline_limit_or_5h(&cfg.headline_limit);
    cfg.weekly_ring = weekly_ring_or_off(&cfg.weekly_ring);
    cfg.color_transition = color_transition_or_step(&cfg.color_transition);
    cfg.theme = theme_or_system(&cfg.theme);
    // A stored pair that crossed over (or predates this setting) is repaired the same order the
    // Mac's own init does: critical first, then watch below it.
    cfg.critical_limit = cfg.critical_limit.clamp(0.02, 1.0);
    cfg.watch_limit = clamp_watch_limit(cfg.watch_limit, cfg.critical_limit);
    let has_split_aa = raw
        .as_deref()
        .and_then(|t| serde_json::from_str::<serde_json::Value>(t).ok())
        .is_some_and(|v| v.get("antialias_border").is_some());
    if !has_split_aa && cfg.antialias != default_antialias() {
        cfg.antialias_border = cfg.antialias.clone();
        cfg.antialias_internal = match cfg.antialias.as_str() {
            "ultra" => "ultra".into(),
            "ssaa8x" => "ssaa8x".into(),
            "ssaa" => "ssaa".into(),
            "vector" | "subpixel" => "subpixel".into(),
            _ => default_antialias_internal(),
        };
    }
    cfg.antialias_border = antialias_border_or_default(&cfg.antialias_border);
    cfg.antialias_internal = antialias_internal_or_default(&cfg.antialias_internal);
    cfg.border_thickness = clamp_border_thickness(cfg.border_thickness);
    cfg.border_color = border_color_or_default(&cfg.border_color);
    cfg.border_opacity = clamp_border_opacity(cfg.border_opacity);
    cfg
}

fn migrate_glm_notch(cfg: &mut Config, raw: &Option<String>) {
    let predates = raw
        .as_deref()
        .and_then(|t| serde_json::from_str::<serde_json::Value>(t).ok())
        .map(|v| v.get("glm_notch_fixed").is_none())
        .unwrap_or(false);
    if !predates {
        return;
    }
    if !cfg.notch_slots.is_empty() && !cfg.notch_slots.iter().any(|s| s.provider == "glm") {
        cfg.notch_slots.push(TraySlot { provider: "glm".into() });
    }
    cfg.glm_notch_fixed = true;
}

fn migrate_opencode_notch(cfg: &mut Config, raw: &Option<String>) {
    let predates = raw
        .as_deref()
        .and_then(|t| serde_json::from_str::<serde_json::Value>(t).ok())
        .map(|v| v.get("opencode_notch_fixed").is_none())
        .unwrap_or(false);
    if !predates {
        return;
    }
    if !cfg.notch_slots.is_empty() && !cfg.notch_slots.iter().any(|s| s.provider == "opencode") {
        cfg.notch_slots.push(TraySlot { provider: "opencode".into() });
    }
    cfg.opencode_notch_fixed = true;
}

fn migrate_commandcode_notch(cfg: &mut Config, raw: &Option<String>) {
    let predates = raw.as_deref()
        .and_then(|text| serde_json::from_str::<serde_json::Value>(text).ok())
        .is_some_and(|value| value.get("commandcode_notch_fixed").is_none());
    if !predates { return; }
    // Only for someone who has Command Code: every other upgrade would gain a ring for an app it
    // has never had.
    if crate::commandcode::present()
        && !cfg.notch_slots.is_empty()
        && !cfg.notch_slots.iter().any(|slot| slot.provider == "commandcode")
    {
        cfg.notch_slots.push(TraySlot { provider: "commandcode".into() });
    }
    cfg.commandcode_notch_fixed = true;
}

fn migrate_copilot_notch(cfg: &mut Config, raw: &Option<String>) {
    let predates = raw
        .as_deref()
        .and_then(|t| serde_json::from_str::<serde_json::Value>(t).ok())
        .map(|v| v.get("copilot_notch_fixed").is_none())
        .unwrap_or(false);
    if !predates {
        return;
    }
    if !cfg.notch_slots.is_empty() && !cfg.notch_slots.iter().any(|s| s.provider == "copilot") {
        cfg.notch_slots.push(TraySlot { provider: "copilot".into() });
    }
    cfg.copilot_notch_fixed = true;
}

fn migrate_qoder_notch(cfg: &mut Config, raw: &Option<String>) {
    let predates = raw
        .as_deref()
        .and_then(|t| serde_json::from_str::<serde_json::Value>(t).ok())
        .map(|v| v.get("qoder_notch_fixed").is_none())
        .unwrap_or(false);
    if !predates {
        return;
    }
    if !cfg.notch_slots.is_empty() && !cfg.notch_slots.iter().any(|s| s.provider == "qoder") {
        cfg.notch_slots.push(TraySlot { provider: "qoder".into() });
    }
    cfg.qoder_notch_fixed = true;
}

fn migrate_workbuddy_notch(cfg: &mut Config, raw: &Option<String>) {
    let predates = raw
        .as_deref()
        .and_then(|t| serde_json::from_str::<serde_json::Value>(t).ok())
        .is_some_and(|v| v.get("workbuddy_notch_fixed").is_none());
    if !predates {
        return;
    }
    if crate::workbuddy::present()
        && !cfg.notch_slots.is_empty()
        && !cfg.notch_slots.iter().any(|s| s.provider == "workbuddy")
    {
        cfg.notch_slots.push(TraySlot { provider: "workbuddy".into() });
    }
    cfg.workbuddy_notch_fixed = true;
}

fn migrate_mistral_notch(cfg: &mut Config, raw: &Option<String>) {
    let predates = raw
        .as_deref()
        .and_then(|t| serde_json::from_str::<serde_json::Value>(t).ok())
        .is_some_and(|v| v.get("mistral_notch_fixed").is_none());
    if !predates {
        return;
    }
    if crate::mistral::present()
        && !cfg.notch_slots.is_empty()
        && !cfg.notch_slots.iter().any(|s| s.provider == "mistral")
    {
        cfg.notch_slots.push(TraySlot { provider: "mistral".into() });
    }
    cfg.mistral_notch_fixed = true;
}

pub fn save(cfg: &Config) {
    let _ = save_checked(cfg);
}

pub fn save_checked(cfg: &Config) -> Result<(), String> {
    let path = config_path();
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|_| "Unable to create the settings folder".to_string())?;
    }
    let txt = serde_json::to_string_pretty(cfg).map_err(|_| "Unable to serialize settings".to_string())?;
    write_atomic(&path, txt.as_bytes()).map_err(|_| "Unable to save settings".to_string())
}

/// Hooks read this file during startup and settings changes. Never expose a truncated JSON file.
pub(crate) fn write_atomic(path: &std::path::Path, contents: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let temporary = path.with_extension(format!("{}.{}.tmp", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(&temporary)?;
    let result = (|| {
        file.write_all(contents)?;
        file.sync_all()?;
        drop(file);
        std::fs::rename(&temporary, path)
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::{
        antialias_border_or_default, antialias_internal_or_default, carry_shared_position, clamp_critical_limit,
        clamp_watch_limit, color_transition_or_step, keep_open_on_upgrade, snap_scale, theme_or_system,
        headline_limit_or_5h, weekly_ring_or_off, without_bom, Config, shown_providers, TraySlot,
    };

    #[test]
    fn the_menu_lists_only_the_providers_switched_on() {
        let slots = |ids: &[&str]| ids.iter().map(|p| TraySlot { provider: p.to_string() }).collect::<Vec<_>>();
        // The reported case: Claude, Codex and Antigravity on; z.ai, OpenCode, Cursor and Copilot
        // still have a snapshot (signed out, or a reading) and used to be listed regardless
        let present = ["claude", "codex", "glm", "opencode", "cursor", "copilot", "gemini"];
        assert_eq!(shown_providers(&present, &slots(&["claude", "codex", "gemini"])), ["claude", "codex", "gemini"]);
        // Kept in the menu's own order, not the choice's
        assert_eq!(shown_providers(&present, &slots(&["gemini", "claude"])), ["claude", "gemini"]);
        // No choice means everything, and so does a choice that matches nothing present
        assert_eq!(shown_providers(&present, &[]), present);
        assert_eq!(shown_providers(&["claude", "codex"], &slots(&["qoder"])), ["claude", "codex"]);
    }

    #[test]
    fn atomic_save_replaces_existing_json_and_leaves_no_temporary_file() {
        let dir = std::env::temp_dir().join(format!("codenotch-config-{}-{:?}", std::process::id(), std::thread::current().id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("config.json");
        super::write_atomic(&path, br#"{"port":48666}"#).unwrap();
        super::write_atomic(&path, br#"{"port":39666}"#).unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), r#"{"port":39666}"#);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1);
        std::fs::remove_file(path).unwrap();
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn reset_switches_default_on_and_round_trip_without_changing_other_settings() {
        let old: Config = serde_json::from_str(r#"{"notch_visible":false,"theme":"light"}"#).unwrap();
        assert!(old.reset_notifications);
        assert!(old.reset_notification_sound);
        assert!(!old.notch_visible);
        assert_eq!(old.theme, "light");
        let chosen = Config { reset_notifications: false, reset_notification_sound: false, ..old };
        let saved = serde_json::to_string(&chosen).unwrap();
        let restored: Config = serde_json::from_str(&saved).unwrap();
        assert!(!restored.reset_notifications);
        assert!(!restored.reset_notification_sound);
        assert!(!restored.notch_visible);
        assert_eq!(restored.theme, "light");
    }

    /// "es", the code the Mac's picker stores too, so both ports name Spanish the same way.
    #[test]
    fn spanish_is_kept_as_its_language_code() {
        let cfg: Config = serde_json::from_str("{\"lang\":\"es\"}").expect("a Spanish config parses");
        assert_eq!(cfg.lang, "es");
    }

    /// What PowerShell 5 writes for `Set-Content -Encoding UTF8`: the same JSON behind a BOM. It used
    /// to read as an unreadable file, and every setting in it fell back to its default.
    #[test]
    fn a_byte_order_mark_keeps_the_settings() {
        let text = without_bom("\u{feff}{\"lang\":\"ko\",\"scale\":0.8,\"notch_edge\":\"left\"}".to_string());
        let cfg: Config = serde_json::from_str(&text).expect("a BOM-prefixed config parses");
        assert_eq!(cfg.lang, "ko");
        assert_eq!(cfg.scale, 0.8);
        assert_eq!(cfg.notch_edge, "left");

        // The migrations read the same text, so they must see past the mark too
        let mut upgraded = Config::default();
        keep_open_on_upgrade(&mut upgraded, Some(&without_bom("\u{feff}{\"notch_visible\":true}".to_string())));
        assert!(!upgraded.notch_on_hover, "an upgrade saved with a BOM still stays open");
    }

    #[test]
    fn text_without_a_mark_is_left_alone() {
        assert_eq!(without_bom("{}".to_string()), "{}");
        // Only a leading mark is one; anywhere else it is content
        assert_eq!(without_bom("{\"a\":\"\u{feff}\"}".to_string()), "{\"a\":\"\u{feff}\"}");
    }

    /// Show on hover is the Mac's default, so a fresh install gets it — but an update must not start
    /// folding a notch whose owner has only ever known it open.
    #[test]
    fn only_a_fresh_install_starts_on_hover() {
        let mut fresh = Config::default();
        keep_open_on_upgrade(&mut fresh, None);
        assert!(fresh.notch_on_hover, "no config file: the Mac's default");

        let mut upgraded = Config::default();
        keep_open_on_upgrade(&mut upgraded, Some(r#"{"notch_visible":true}"#));
        assert!(!upgraded.notch_on_hover, "saved before the setting existed: stays open");

        for chosen in [true, false] {
            let mut c = Config { notch_on_hover: chosen, ..Default::default() };
            keep_open_on_upgrade(&mut c, Some(&format!(r#"{{"notch_on_hover":{chosen}}}"#)));
            assert_eq!(c.notch_on_hover, chosen, "a choice already made is kept");
        }
    }

    /// The Mac keeps one offset per edge; sliding the notch along one must not move it on another.
    #[test]
    fn each_edge_keeps_its_own_place() {
        let mut c = Config::default();
        assert_eq!(c.along("right"), 0.5, "an edge never slid along is centred");
        c.set_along("right", 0.2);
        assert_eq!(c.along("right"), 0.2);
        assert_eq!(c.along("top"), 0.5, "sliding it on the right left the top where it was");
        c.set_along("top", 7.0);
        assert_eq!(c.along("top"), 1.0, "and it can never be put past the end of an edge");
    }

    #[test]
    fn the_shared_position_moves_to_the_edge_the_notch_was_on() {
        let mut c = Config { notch_y: 0.3, notch_edge: "left".into(), ..Default::default() };
        carry_shared_position(&mut c);
        assert_eq!(c.along("left"), 0.3, "an existing config keeps its place");
        assert_eq!(c.along("right"), 0.5, "the edges it was not on start centred");
        // Once carried over, a later load leaves it alone even though notch_y still reads 0.3
        c.set_along("left", 0.8);
        carry_shared_position(&mut c);
        assert_eq!(c.along("left"), 0.8);
        // A centred config has nothing to carry, so nothing is written for it
        let mut centred = Config::default();
        carry_shared_position(&mut centred);
        assert!(centred.notch_along.is_empty());
    }

    #[test]
    fn the_shared_position_is_read_but_never_written_again() {
        let mut v = serde_json::to_value(Config { notch_y: 0.3, ..Default::default() }).unwrap();
        assert!(v.get("notch_y").is_none(), "{v}");
        v["notch_y"] = serde_json::json!(0.3);
        let back: Config = serde_json::from_value(v).unwrap();
        assert_eq!(back.notch_y, 0.3);
    }

    #[test]
    fn a_saved_scale_snaps_to_the_nearest_size() {
        assert_eq!(snap_scale(0.4), 0.8);
        assert_eq!(snap_scale(0.85), 0.8);
        assert_eq!(snap_scale(0.9), 1.0);
        assert_eq!(snap_scale(1.0), 1.0);
        assert_eq!(snap_scale(1.2), 1.25);
        assert_eq!(snap_scale(3.0), 1.25);
    }

    #[test]
    fn the_main_ring_reads_the_short_limit_unless_the_week_is_chosen() {
        assert_eq!(Config::default().headline_limit, "5h");
        assert_eq!(serde_json::from_str::<Config>("{}").unwrap().headline_limit, "5h");
        assert_eq!(headline_limit_or_5h("weekly"), "weekly");
        assert_eq!(headline_limit_or_5h("Weekly"), "5h");
        assert_eq!(headline_limit_or_5h(""), "5h");
    }

    #[test]
    fn only_the_two_placements_are_kept() {
        assert_eq!(weekly_ring_or_off("inside"), "inside");
        assert_eq!(weekly_ring_or_off("outside"), "outside");
        assert_eq!(weekly_ring_or_off("Inside"), "off");
        assert_eq!(weekly_ring_or_off(""), "off");
        assert_eq!(color_transition_or_step("ramp"), "ramp");
        assert_eq!(color_transition_or_step("Ramp"), "hard_step");
        assert_eq!(color_transition_or_step(""), "hard_step");
        assert_eq!(theme_or_system("light"), "light");
        assert_eq!(theme_or_system("dark"), "dark");
        assert_eq!(theme_or_system("Dark"), "system");
        assert_eq!(theme_or_system(""), "system");
    }

    #[test]
    fn watch_and_critical_limits_never_cross() {
        let near = |a: f64, b: f64| (a - b).abs() < 1e-9;
        assert_eq!(clamp_watch_limit(0.5, 0.7), 0.5, "inside the gap, untouched");
        assert!(near(clamp_watch_limit(0.9, 0.7), 0.69), "pushed back below critical");
        assert_eq!(clamp_watch_limit(0.0, 0.7), 0.01, "never below the floor");
        assert_eq!(clamp_watch_limit(0.5, 0.0), 0.01, "a critical of 0 still leaves a floor");

        assert_eq!(clamp_critical_limit(0.7, 0.5), 0.7, "inside the gap, untouched");
        assert!(near(clamp_critical_limit(0.4, 0.5), 0.51), "pushed back above watch");
        assert_eq!(clamp_critical_limit(2.0, 0.5), 1.0, "never past 100%");
        assert_eq!(clamp_critical_limit(0.7, 1.0), 1.0, "a watch of 100% still leaves a ceiling");
    }

    #[test]
    fn theme_preserves_the_rest_of_a_config_when_it_is_missing_or_malformed() {
        let old: Config = serde_json::from_str(r#"{"notch_visible":false}"#).unwrap();
        assert_eq!(old.theme, "system", "an existing config follows Windows");
        assert!(!old.notch_visible, "the existing choice survives");

        for (raw, expected) in [
            (r#""light""#, "light"),
            (r#""dark""#, "dark"),
            (r#""Light""#, "system"),
            ("true", "system"),
            ("[]", "system"),
            ("{}", "system"),
            ("null", "system"),
        ] {
            let cfg: Config =
                serde_json::from_str(&format!(r#"{{"theme":{raw},"notch_visible":false}}"#))
                    .unwrap();
            assert_eq!(cfg.theme, expected, "{raw} resolves safely");
            assert!(
                !cfg.notch_visible,
                "{raw} did not discard the rest of the config"
            );
        }

        let saved = serde_json::to_value(Config {
            theme: "light".into(),
            ..Default::default()
        })
        .unwrap();
        assert_eq!(
            saved.get("theme").and_then(|value| value.as_str()),
            Some("light")
        );
    }

    #[test]
    fn antialias_options_include_ssaa8x_and_ultra() {
        assert_eq!(antialias_border_or_default("ssaa8x"), "ssaa8x");
        assert_eq!(antialias_border_or_default("ultra"), "ultra");
        assert_eq!(antialias_border_or_default("invalid"), "ssaa");
        assert_eq!(antialias_internal_or_default("ssaa8x"), "ssaa8x");
        assert_eq!(antialias_internal_or_default("ultra"), "ultra");
        assert_eq!(antialias_internal_or_default("vector"), "ssaa");
        let def = Config::default();
        assert_eq!(def.antialias_border, "ssaa");
        assert_eq!(def.antialias_internal, "ssaa");
        assert!((def.border_thickness - 2.5).abs() < 1e-6);
        assert!((def.border_opacity - 0.15).abs() < 1e-6);
    }
}
