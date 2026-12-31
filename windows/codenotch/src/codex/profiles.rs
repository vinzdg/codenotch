//! Conventional Codex homes. Only the public account view crosses the Tauri boundary.
use super::{fetch_usage, load_credential, now_ms, read_direct, recover_default, Credential, LiveErr};
use crate::{config::{self, Config}, lock_or_recover, usage::UsageSnapshot, AppState};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeSet, fs, path::{Path, PathBuf}, time::Duration};
use tauri::{AppHandle, Emitter, Manager};

const DEFAULT: &str = "codex";
const POLL_MS: u64 = 300_000;
const ABSENT_MS: u64 = 600_000;
const STAGGER: Duration = Duration::from_secs(2);

#[derive(Clone, Serialize)]
pub struct Account {
    pub id: String,
    pub name: String,
    pub enabled: bool,
    pub snapshot: UsageSnapshot,
    /// Other monitored profiles signed in to this same ChatGPT user and workspace,
    /// which would only show this quota twice. Signing an extra in again fixes it.
    pub same_as: Vec<String>,
}

/// Reject redirects at both boundaries, including Windows directory junctions. Repeat
/// this before opening credentials, since a folder can change after discovery.
pub(super) fn linked(path: &Path) -> bool {
    let meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(e) => return e.kind() != std::io::ErrorKind::NotFound,
    };
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if meta.file_attributes() & 0x400 != 0 { return true; } // FILE_ATTRIBUTE_REPARSE_POINT
    }
    meta.file_type().is_symlink()
}

pub(super) fn safe_home(dir: &Path) -> bool {
    !linked(dir) && !linked(&dir.join("auth.json"))
}

pub(super) fn auth_file(dir: &Path) -> Option<PathBuf> {
    let file = dir.join("auth.json");
    (safe_home(dir) && file.is_file()).then_some(file)
}

fn valid_slug(slug: &str) -> bool {
    !slug.is_empty() && slug.len() <= 64 && !slug.starts_with('-') && !slug.ends_with('-')
        && slug.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

fn normalize_slug(name: &str) -> Option<String> {
    let slug = name.split_whitespace().collect::<Vec<_>>().join("-").to_ascii_lowercase();
    valid_slug(&slug).then_some(slug)
}

/// Reserve the name even on case-sensitive volumes. An existing folder may
/// belong to another client, including when it has no file-backed credentials.
pub(super) fn create_profile(home: &Path, name: &str) -> Result<(String, PathBuf), &'static str> {
    let slug = normalize_slug(name).ok_or("invalid")?;
    let folder = format!(".codex-{slug}");
    for entry in fs::read_dir(home).map_err(|_| "unavailable")? {
        let entry = entry.map_err(|_| "unavailable")?;
        if entry.file_name().to_str().is_some_and(|n| n.eq_ignore_ascii_case(&folder)) {
            return Err("duplicate");
        }
    }
    let dir = home.join(folder);
    fs::create_dir(&dir).map_err(|e| match e.kind() {
        std::io::ErrorKind::AlreadyExists => "duplicate",
        _ => "unavailable",
    })?;
    Ok((format!("codex@{slug}"), dir))
}

/// The folder is the source of the id, never the reverse. A disabled profile is
/// discovered from file metadata alone, without parsing its sign-in.
fn discover(home: &Path) -> Vec<(String, PathBuf)> {
    let default = home.join(".codex");
    let mut result = vec![(DEFAULT.to_string(), default.clone())];
    let Ok(entries) = fs::read_dir(home) else { return result };
    let mut candidates = entries.flatten().filter_map(|entry| {
        let name = entry.file_name().to_str()?.to_ascii_lowercase();
        let slug = name.strip_prefix(".codex-")?;
        if !valid_slug(slug) { return None; }
        let dir = entry.path();
        auth_file(&dir)?;
        Some((format!("codex@{slug}"), dir))
    }).collect::<Vec<_>>();
    candidates.sort();
    let mut seen = BTreeSet::new();
    if !linked(&default) {
        if let Ok(dir) = default.canonicalize() { seen.insert(dir); }
    }
    for (id, dir) in candidates {
        if result.last().is_some_and(|(prev, _)| prev == &id) { continue; }
        if dir.canonicalize().is_ok_and(|path| seen.insert(path)) {
            result.push((id, dir));
        }
    }
    result
}

/// Compare identities across restarts without storing an account id, token or email.
/// A refreshed token for the same account does not invalidate its reading.
#[derive(Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
enum Owner {
    #[default]
    Unknown, // old codex.json or no reading yet
    Managed, // default recovered without file credentials
    SignedIn([u8; 32]),
}

fn owner(credential: Option<&Credential>) -> Owner {
    use ring::digest::{Context, SHA256};
    let Some(cred) = credential else { return Owner::Managed };
    let mut hash = Context::new(&SHA256);
    hash.update(cred.account_id.as_bytes());
    // Multiple users can share a workspace id.
    if let Some(claims) = super::jwt_claims(&cred.access_token) {
        if let Some(sub) = claims.get("sub").and_then(|s| s.as_str()) {
            hash.update(&[0]);
            hash.update(sub.as_bytes());
        }
    }
    let mut bytes = [0; 32];
    bytes.copy_from_slice(hash.finish().as_ref());
    Owner::SignedIn(bytes)
}

#[derive(Default, Serialize, Deserialize)]
struct Cache {
    // Retain the old top-level fields in codex.json, including backoff_until.
    #[serde(flatten)]
    snapshot: UsageSnapshot,
    #[serde(default)]
    owner: Owner,
    /// Ignore rollouts predating a change of login in the default home.
    #[serde(default)]
    rollouts_since: u64,
}

impl Cache {
    fn save(&self, path: &Path) {
        let Ok(data) = serde_json::to_vec_pretty(self) else { return };
        if let Some(dir) = path.parent() { let _ = fs::create_dir_all(dir); }
        if config::write_atomic(path, &data).is_err() {
            crate::applog("codex: unable to save cached usage");
        }
    }
}

struct Profile {
    id: String,
    dir: PathBuf,
    enabled: bool,
    cache_path: PathBuf,
    cache: Cache,
    due_at: u64,
    in_flight: bool,
}

impl Profile {
    fn restore(id: String, dir: PathBuf, enabled: bool, cache_dir: &Path) -> Self {
        let cache_path = cache_dir.join(format!("{id}.json"));
        let saved = if linked(&cache_path) { None } else { fs::read(&cache_path).ok() };
        let mut cache = saved.and_then(|bytes| serde_json::from_slice::<Cache>(&bytes).ok()).unwrap_or_default();
        if !cache.snapshot.windows.is_empty() { cache.snapshot.status = "stale".into(); }
        let mut profile = Self { id, dir, enabled, cache_path, cache, due_at: 0, in_flight: false };
        if enabled {
            profile.revalidate();
        } else if profile.cache.owner != Owner::Unknown || !profile.cache.snapshot.windows.is_empty() {
            profile.clear();
        }
        profile
    }

    fn revalidate(&mut self) {
        let credential = load_credential(&self.dir);
        let current = owner(credential.as_ref());
        // Migrate a legacy codex.json once. Managed readings now have an explicit owner.
        if self.cache.owner == Owner::Unknown && (self.id == DEFAULT || self.cache.snapshot.windows.is_empty()) {
            self.cache.owner = current;
        } else {
            self.check_owner(current);
        }
        if self.id != DEFAULT && credential.is_none_or(|c| c.expired) {
            self.in_flight = false;
            self.cache.snapshot = UsageSnapshot {
                status: "needsAuth".into(), backoff_until: self.cache.snapshot.backoff_until,
                ..Default::default()
            };
            self.cache.save(&self.cache_path);
        }
        if matches!(self.cache.snapshot.status.as_str(), "needsAuth" | "absent") {
            self.due_at = 0;
        }
    }

    fn view(&self) -> Account {
        let name = match self.id.strip_prefix("codex@") {
            Some(slug) => format!("Codex ({slug})"),
            None => "Codex".into(),
        };
        let snapshot = if self.enabled { self.cache.snapshot.clone() }
            else { UsageSnapshot { status: "disabled".into(), ..Default::default() } };
        Account { id: self.id.clone(), name, enabled: self.enabled, snapshot, same_as: Vec::new() }
    }

    /// The sign-in this profile last read. A paused profile is never opened, and a
    /// default without file credentials cannot be told apart, so neither matches.
    fn signed_in(&self) -> Option<[u8; 32]> {
        match self.cache.owner {
            Owner::SignedIn(hash) if self.enabled => Some(hash),
            _ => None,
        }
    }

    /// Switching off discards readings and invalidates an outstanding request.
    /// A 429 still applies after a switch, account change, or restart.
    fn clear(&mut self) {
        let backoff_until = self.cache.snapshot.backoff_until;
        self.cache = Cache::default();
        self.cache.snapshot.backoff_until = backoff_until;
        if self.id == DEFAULT { self.cache.rollouts_since = now_ms(); }
        self.in_flight = false;
        self.due_at = 0;
        self.cache.save(&self.cache_path);
    }

    fn check_owner(&mut self, current: Owner) -> bool {
        if self.cache.owner == current { return false; }
        self.clear();
        self.cache.owner = current;
        true
    }

    fn set_enabled(&mut self, enabled: bool) {
        if self.enabled == enabled { return; }
        self.enabled = enabled;
        self.clear();
    }
}

#[derive(Default)]
pub struct Profiles(Vec<Profile>);

impl Profiles {
    pub fn load(cfg: &Config) -> Self {
        let mut profiles = Self::default();
        profiles.rescan(cfg);
        profiles
    }

    fn rescan(&mut self, cfg: &Config) {
        if let (Some(home), Some(dir)) = (dirs::home_dir(), config::config_path().parent()) {
            self.scan_at(&home, cfg, dir);
        }
    }

    fn scan_at(&mut self, home: &Path, cfg: &Config, cache_dir: &Path) {
        let mut old = std::mem::take(&mut self.0);
        for (id, dir) in discover(home) {
            let profile = if let Some(i) = old.iter().position(|p| p.id == id) {
                let mut p = old.swap_remove(i);
                p.dir = dir;
                if p.enabled { p.revalidate(); }
                p
            } else {
                let enabled = cfg.codex_profiles.get(&id).copied().unwrap_or(id == DEFAULT);
                Profile::restore(id, dir, enabled, cache_dir)
            };
            self.0.push(profile);
        }
        for mut removed in old { removed.clear(); }
    }

    pub fn snapshot(&self, id: &str) -> Option<UsageSnapshot> {
        self.0.iter().find(|p| p.id == id).map(|p| p.view().snapshot)
    }

    fn views(&self) -> Vec<Account> {
        self.0.iter().map(|p| {
            let mut view = p.view();
            if let Some(hash) = p.signed_in() {
                view.same_as = self.0.iter()
                    .filter(|other| other.id != p.id && other.signed_in() == Some(hash))
                    .map(|other| other.id.clone())
                    .collect();
            }
            view
        }).collect()
    }

    /// Any extra can be signed in again: after an expiry, or to replace an account,
    /// for instance one that became a copy of another profile's. The default home
    /// belongs to the Codex app and CLI, which switch its account themselves.
    pub(super) fn reauth_dir(&self, id: &str) -> Option<PathBuf> {
        let p = self.0.iter().find(|p| p.id == id && p.id != DEFAULT)?;
        (safe_home(&p.dir) && p.dir.is_dir()).then(|| p.dir.clone())
    }

    /// Repeat discovery, but update just the signed-in profile. The login
    /// worker must not open credentials or revalidate the default account.
    fn rescan_login(&mut self, home: &Path, cache_dir: &Path, id: &str, dir: &Path) -> Option<&mut Profile> {
        let (found, folder) = discover(home).into_iter().find(|(key, _)| key == id && key != DEFAULT)?;
        if folder != dir { return None; }
        if !self.0.iter().any(|p| p.id == found) {
            self.0.push(Profile::restore(found, folder, false, cache_dir));
            self.0.sort_by(|a, b| a.id.cmp(&b.id));
        }
        self.0.iter_mut().find(|p| p.id == id && p.dir == dir)
    }

    fn profile_mut(&mut self, id: &str) -> Result<&mut Profile, String> {
        self.0.iter_mut().find(|p| p.id == id).ok_or_else(|| "Unknown Codex account".into())
    }

    fn request_refresh(&mut self, id: &str, now: u64) -> Result<bool, String> {
        let p = self.profile_mut(id)?;
        if !p.enabled { return Err("Paused Codex account".into()); }
        if p.in_flight || p.cache.snapshot.backoff_until > now { return Ok(false); }
        p.due_at = 0;
        Ok(true)
    }

    fn begin(&mut self, now: u64) -> Option<Job> {
        let p = self.0.iter_mut().filter(|p| p.enabled && !p.in_flight && p.due_at <= now)
            .min_by_key(|p| p.due_at)?;
        let credential = load_credential(&p.dir);
        let changed = p.check_owner(owner(credential.as_ref()));
        p.in_flight = true;
        Some(Job { id: p.id.clone(), dir: p.dir.clone(), cache_path: p.cache_path.clone(),
            credential, changed, rollouts_since: p.cache.rollouts_since, backoff_until: p.cache.snapshot.backoff_until })
    }

    fn finish(&mut self, job: Job, snapshot: UsageSnapshot, now: u64) {
        let Ok(p) = self.profile_mut(&job.id) else {
            if snapshot.backoff_until > now {
                let mut cache = Cache::default();
                cache.snapshot.backoff_until = snapshot.backoff_until;
                cache.save(&job.cache_path);
            }
            return;
        };
        if snapshot.backoff_until > now {
            p.cache.snapshot.backoff_until = snapshot.backoff_until;
        }
        // A toggle, rescan or login change may have occurred during the HTTP request.
        if !p.in_flight || !p.enabled {
            p.cache.save(&p.cache_path);
            return;
        }
        p.in_flight = false;
        if p.check_owner(owner(load_credential(&p.dir).as_ref())) { return; }
        let interval = if snapshot.status == "absent" { ABSENT_MS } else { POLL_MS };
        p.due_at = now.saturating_add(interval).max(snapshot.backoff_until);
        p.cache.snapshot = snapshot;
        p.cache.save(&p.cache_path);
    }
}

/// A single worker keeps HTTP calls staggered and never holds the state lock on the network.
struct Job {
    id: String,
    dir: PathBuf,
    cache_path: PathBuf,
    credential: Option<Credential>,
    changed: bool,
    rollouts_since: u64,
    backoff_until: u64,
}

impl Job {
    fn read(
        &self,
        fetch: impl FnOnce(&Credential) -> Result<serde_json::Value, LiveErr>,
        present: impl FnOnce() -> bool,
    ) -> UsageSnapshot {
        let default = self.id == DEFAULT;
        if default && self.credential.is_none() && (!safe_home(&self.dir) || !present()) {
            return UsageSnapshot { status: "absent".into(), backoff_until: self.backoff_until, ..Default::default() };
        }
        let snap = read_direct(self.credential.as_ref(), default, self.backoff_until, fetch);
        if default && safe_home(&self.dir) { recover_default(snap, self.rollouts_since) } else { snap }
    }
}

pub fn accounts(app: &AppHandle) -> Vec<Account> {
    let st = app.state::<AppState>();
    let profiles = lock_or_recover(&st.codex);
    profiles.views()
}

fn broadcast(app: &AppHandle) {
    // Keep publications ordered across the poller and Settings without holding
    // profile state while Tauri delivers events.
    static PUBLISH: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _publishing = lock_or_recover(&PUBLISH);
    let views = accounts(app);
    if let Some(default) = views.iter().find(|a| a.id == DEFAULT) {
        let snapshot = if default.enabled { default.snapshot.clone() }
            else { UsageSnapshot { status: "absent".into(), ..Default::default() } };
        let _ = app.emit("codex", &snapshot);
    }
    let _ = app.emit("codex_accounts", &views);
}

#[tauri::command]
pub fn get_codex_accounts(app: AppHandle) -> Vec<Account> {
    accounts(&app)
}

#[tauri::command]
pub fn rescan_codex_accounts(app: AppHandle) -> Vec<Account> {
    let st = app.state::<AppState>();
    {
        let cfg = lock_or_recover(&st.cfg);
        lock_or_recover(&st.codex).rescan(&cfg);
    }
    broadcast(&app);
    accounts(&app)
}

fn enable_new_profile(cfg: &mut Config, id: &str) {
    cfg.codex_profiles.insert(id.to_string(), true);
    // An empty selection already includes all providers. Preserve the other
    // slots and the legacy provider list when Codex had been hidden.
    if !cfg.notch_slots.is_empty() && !cfg.notch_slots.iter().any(|s| s.provider == DEFAULT) {
        cfg.notch_slots.push(config::TraySlot { provider: DEFAULT.into() });
        cfg.notch_providers = cfg.notch_slots.iter().map(|s| s.provider.clone()).collect();
    }
}

/// Complete in Rust even if Settings was closed while the browser was open.
pub(super) fn finish_login(app: &AppHandle, id: &str, dir: &Path, adding: bool) -> Result<(), ()> {
    let home = dirs::home_dir().ok_or(())?;
    let cache = config::config_path();
    let st = app.state::<AppState>();
    let mut slots = None;
    {
        let mut cfg = lock_or_recover(&st.cfg);
        let mut profiles = lock_or_recover(&st.codex);
        let profile = profiles.rescan_login(&home, cache.parent().ok_or(())?, id, dir).ok_or(())?;
        if adding {
            let mut next = cfg.clone();
            enable_new_profile(&mut next, id);
            config::save_checked(&next).map_err(|_| ())?;
            if next.notch_slots != cfg.notch_slots { slots = Some(next.notch_slots.clone()); }
            *cfg = next;
            profile.enabled = true;
        }
        // Invalidate an old reading/request and poll immediately, respecting any 429.
        profile.clear();
    }
    if let Some(slots) = slots { let _ = app.emit("notch_slots", slots); }
    broadcast(app);
    Ok(())
}

#[tauri::command]
pub fn set_codex_account_enabled(app: AppHandle, id: String, enabled: bool) -> Result<(), String> {
    let st = app.state::<AppState>();
    {
        let mut cfg = lock_or_recover(&st.cfg);
        let mut profiles = lock_or_recover(&st.codex);
        let p = profiles.profile_mut(&id)?;
        if enabled && id != DEFAULT && auth_file(&p.dir).is_none() {
            return Err("Codex profile unavailable".into());
        }
        let mut next = cfg.clone();
        next.codex_profiles.insert(id, enabled);
        config::save_checked(&next)?;
        *cfg = next;
        p.set_enabled(enabled);
    }
    broadcast(&app);
    Ok(())
}

pub fn request_refresh(app: &AppHandle, id: &str) -> Result<bool, String> {
    let st = app.state::<AppState>();
    let mut profiles = lock_or_recover(&st.codex);
    profiles.request_refresh(id, now_ms())
}

pub fn start(app: AppHandle) {
    std::thread::spawn(move || {
        broadcast(&app);
        let st = app.state::<AppState>();
        loop {
            let job = lock_or_recover(&st.codex).begin(now_ms());
            let Some(job) = job else {
                std::thread::sleep(Duration::from_secs(1));
                continue;
            };
            if job.changed { broadcast(&app); }
            let snapshot = job.read(fetch_usage, super::present);
            lock_or_recover(&st.codex).finish(job, snapshot, now_ms());
            broadcast(&app);
            std::thread::sleep(STAGGER);
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    struct Home(PathBuf);

    impl Home {
        fn new() -> Self {
            use std::sync::atomic::{AtomicU64, Ordering};
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let root = std::env::temp_dir().join(format!("codenotch-codex-{}-{}-{}",
                std::process::id(), now_ms(), NEXT.fetch_add(1, Ordering::Relaxed)));
            fs::create_dir(&root).unwrap();
            Self(root)
        }

        fn login(&self, folder: &str, account: &str, token: &str) -> PathBuf {
            let dir = self.0.join(folder);
            fs::create_dir_all(&dir).unwrap();
            let path = dir.join("auth.json");
            fs::write(&path, json!({"tokens":{"access_token":token,"account_id":account}}).to_string()).unwrap();
            path
        }

        fn cache(&self) -> PathBuf { self.0.join("cache") }

        fn profiles(&self, enabled: &[&str]) -> Profiles {
            let mut cfg = Config::default();
            for id in enabled { cfg.codex_profiles.insert(id.to_string(), true); }
            let mut profiles = Profiles::default();
            profiles.scan_at(&self.0, &cfg, &self.cache());
            profiles
        }
    }

    impl Drop for Home {
        fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); }
    }

    fn reply(pct: u32) -> Value {
        json!({
            "rate_limit":{"primary_window":{"used_percent":pct},"secondary_window":{"used_percent":11}},
            "additional_rate_limits":[{"limit_name":"Spark","rate_limit":{"primary_window":{"used_percent":99}}}],
            "code_review_rate_limit":{"primary_window":{"used_percent":1}}
        })
    }

    fn poll(profiles: &mut Profiles, id: &str, fetch: impl FnOnce(&Credential) -> Result<Value, LiveErr>) {
        let job = profiles.begin(now_ms()).expect("one profile due");
        assert_eq!(job.id, id);
        // No installed default in this fixture. Successful default replies include both
        // windows so the tests never need a native client or the real session tree.
        let snap = job.read(fetch, || false);
        profiles.finish(job, snap, now_ms());
    }

    #[test]
    fn account_names_normalize_to_discoverable_slugs() {
        assert_eq!(normalize_slug("  My   Team_2  ").as_deref(), Some("my-team_2"));
        assert_eq!(normalize_slug("2").as_deref(), Some("2"));
        assert!(normalize_slug(&"A".repeat(64)).is_some());
        assert!(normalize_slug(&"a".repeat(65)).is_none());
        for name in ["", "  ", "-a", "a- ", ".codex", "../x", "a\\b", "a:b", "a@b", "josué"] {
            assert!(normalize_slug(name).is_none());
        }
    }

    #[test]
    fn creation_reserves_only_a_new_extra_and_refuses_case_insensitive_duplicates() {
        let home = Home::new();
        assert_eq!(create_profile(&home.0, "../bad").unwrap_err(), "invalid");
        assert_eq!(fs::read_dir(&home.0).unwrap().count(), 0);
        let (id, dir) = create_profile(&home.0, " My Team ").unwrap();
        assert_eq!(id, "codex@my-team");
        assert_eq!(dir, home.0.join(".codex-my-team"));
        assert!(dir.is_dir() && !home.0.join(".codex").exists());
        assert_eq!(create_profile(&home.0, "MY-Team").unwrap_err(), "duplicate");
        fs::create_dir(home.0.join(".codex-Other")).unwrap();
        assert_eq!(create_profile(&home.0, "other").unwrap_err(), "duplicate");
        assert_eq!(fs::read_dir(&home.0).unwrap().count(), 2);
    }

    #[test]
    fn signed_in_extra_is_discovered_and_enabled_without_switching_other_accounts() {
        let home = Home::new();
        home.login(".codex-work", "fixture", "sample");
        let mut profiles = home.profiles(&[]);
        let (id, dir) = create_profile(&home.0, "2").unwrap();
        assert!(profiles.rescan_login(&home.0, &home.cache(), &id, &dir).is_none());
        fs::write(dir.join("auth.json"), "{}").unwrap();
        assert!(profiles.rescan_login(&home.0, &home.cache(), DEFAULT, &dir).is_none());
        assert!(profiles.rescan_login(&home.0, &home.cache(), &id, &home.0.join(".codex-work")).is_none());
        let mut cfg = Config::default();
        cfg.notch_slots.push(config::TraySlot { provider: "cursor".into() });
        enable_new_profile(&mut cfg, &id);
        assert_eq!(cfg.notch_providers, ["cursor", "codex"]);
        assert_eq!(cfg.codex_profiles.get(&id), Some(&true));
        let added = profiles.rescan_login(&home.0, &home.cache(), &id, &dir).unwrap();
        added.set_enabled(true);
        assert!(profiles.request_refresh(&id, now_ms()).unwrap());
        assert_eq!(profiles.snapshot("codex@work").unwrap().status, "disabled");
        let mut all = Config::default();
        enable_new_profile(&mut all, &id);
        assert!(all.notch_slots.is_empty());
    }

    #[test]
    fn any_known_extra_can_sign_in_again_but_never_the_default() {
        let home = Home::new();
        home.login(".codex", "main", "sample");
        let file = home.login(".codex-Work", "extra", "x.eyJleHAiOjF9.x");
        let paused = home.login(".codex-paused", "other", "sample");
        let mut profiles = home.profiles(&["codex@work"]);
        assert_eq!(profiles.snapshot("codex@work").unwrap().status, "needsAuth");
        assert_eq!(profiles.reauth_dir("codex@work").as_deref(), file.parent());
        // A working login can be replaced too, and so can a paused profile's.
        profiles.profile_mut("codex@work").unwrap().cache.snapshot.status = "ok".into();
        assert_eq!(profiles.reauth_dir("codex@work").as_deref(), file.parent());
        assert_eq!(profiles.reauth_dir("codex@paused").as_deref(), paused.parent());
        assert!(profiles.reauth_dir(DEFAULT).is_none());
        assert!(profiles.reauth_dir("codex@missing").is_none());
        fs::remove_dir_all(paused.parent().unwrap()).unwrap();
        assert!(profiles.reauth_dir("codex@paused").is_none());
    }

    /// A JWT whose only claim is the ChatGPT user, the way Codex's access tokens carry it.
    fn token(sub: &str) -> String {
        use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
        format!("x.{}.x", URL_SAFE_NO_PAD.encode(json!({ "sub": sub }).to_string()))
    }

    #[test]
    fn profiles_signed_in_to_the_same_user_and_workspace_point_at_each_other() {
        let home = Home::new();
        home.login(".codex", "team", &token("alice"));
        home.login(".codex-2", "team", &token("alice"));
        home.login(".codex-3", "team", &token("bob")); // another member of the workspace
        home.login(".codex-4", "personal", &token("alice")); // the same user's other workspace
        home.login(".codex-5", "team", &token("alice")); // paused, so never opened
        let mut profiles = home.profiles(&["codex@2", "codex@3", "codex@4"]);
        let same = |profiles: &Profiles, id: &str| profiles.views().into_iter().find(|a| a.id == id).unwrap().same_as;
        assert_eq!(same(&profiles, DEFAULT), ["codex@2"]);
        assert_eq!(same(&profiles, "codex@2"), ["codex"]);
        for id in ["codex@3", "codex@4", "codex@5"] { assert!(same(&profiles, id).is_empty(), "{id}"); }
        for (id, used) in [(DEFAULT, 18), ("codex@2", 18), ("codex@3", 40), ("codex@4", 7)] {
            poll(&mut profiles, id, |_| Ok(reply(used)));
        }
        // A refreshed token for the same account is still the same account.
        home.login(".codex-2", "team", &(token("alice") + "renewed"));
        profiles.request_refresh("codex@2", now_ms()).unwrap();
        poll(&mut profiles, "codex@2", |_| Ok(reply(19)));
        assert_eq!(same(&profiles, "codex@2"), ["codex"]);
        // Signing the copy in to another account clears the warning on both rows.
        home.login(".codex-2", "team", &token("carol"));
        profiles.request_refresh("codex@2", now_ms()).unwrap();
        poll(&mut profiles, "codex@2", |c| { assert_eq!(c.account_id, "team"); Ok(reply(63)) });
        assert!(same(&profiles, DEFAULT).is_empty() && same(&profiles, "codex@2").is_empty());
        // Pausing one of two copies clears the warning as well.
        home.login(".codex-3", "team", &token("alice"));
        profiles.request_refresh("codex@3", now_ms()).unwrap();
        poll(&mut profiles, "codex@3", |_| Ok(reply(18)));
        assert_eq!(same(&profiles, DEFAULT), ["codex@3"]);
        profiles.profile_mut("codex@3").unwrap().set_enabled(false);
        assert!(same(&profiles, DEFAULT).is_empty());
    }

    #[test]
    fn discovery_requires_auth_and_opt_in_and_deduplicates_ids_on_rescan() {
        let home = Home::new();
        for folder in [".codex-", ".codex--invalid", ".codex-bad.name", ".codex-bad name",
            ".codex-Team_1", ".codex-team_1", ".codex-2"] {
            home.login(folder, "fixture", "sample");
        }
        fs::create_dir_all(home.0.join(".codex-empty/sessions")).unwrap();
        fs::write(home.0.join(".codex-empty/config.toml"), "").unwrap();
        for invalid in ["", "..", "a@b", "a/b", "a\\b", "-a", "a-"] { assert!(!valid_slug(invalid)); }
        assert!(!valid_slug(&"a".repeat(65)));

        let mut profiles = home.profiles(&[]);
        let ids = profiles.0.iter().map(|p| p.id.as_str()).collect::<Vec<_>>();
        assert_eq!(ids, ["codex", "codex@2", "codex@team_1"]);
        assert!(profiles.0[0].enabled);
        assert!(profiles.0[1..].iter().all(|p| !p.enabled && p.cache.owner == Owner::Unknown));
        assert_eq!(profiles.0[2].view().name, "Codex (team_1)");
        assert!(profiles.request_refresh("codex@2", now_ms()).is_err());
        assert!(profiles.request_refresh("codex@missing", now_ms()).is_err());
        assert!(profiles.snapshot("codex@missing").is_none());
        assert!(!home.cache().exists());
        home.login(".codex-new", "new", "sample");
        fs::remove_file(home.0.join(".codex-2/auth.json")).unwrap();
        profiles.scan_at(&home.0, &Config::default(), &home.cache());
        assert!(profiles.snapshot("codex@2").is_none());
        assert_eq!(profiles.snapshot("codex@new").unwrap().status, "disabled");
    }

    #[cfg(any(windows, unix))]
    #[test]
    fn redirects_are_rejected_even_after_discovery() {
        #[cfg(unix)]
        use std::os::unix::fs::{symlink as link_dir, symlink as link_file};
        #[cfg(windows)]
        use std::os::windows::fs::{symlink_dir as link_dir, symlink_file as link_file};

        let home = Home::new();
        let original = home.login(".codex", "original", "sample");
        let extra = home.login(".codex-work", "extra", "other");
        let mut profiles = home.profiles(&["codex@work"]);
        let link = link_dir(home.0.join(".codex"), home.0.join(".codex-alias"));
        #[cfg(windows)]
        if link.as_ref().err().and_then(|e| e.raw_os_error()) == Some(1314) {
            return; // Windows requires Developer Mode or the create-symbolic-links privilege.
        }
        link.unwrap();
        fs::remove_file(&extra).unwrap();
        link_file(original, extra).unwrap();
        assert_eq!(discover(&home.0).len(), 1);
        poll(&mut profiles, DEFAULT, |_| Ok(reply(21)));
        poll(&mut profiles, "codex@work", |_| panic!("redirected auth was used"));
        assert_eq!(profiles.snapshot("codex@work").unwrap().status, "needsAuth");
    }

    #[test]
    fn the_two_live_readings_keep_their_windows_and_rotate_credentials_independently() {
        let home = Home::new();
        home.login(".codex", "first-account", "first-token");
        home.login(".codex-2", "second-account", "second-token");
        let mut profiles = home.profiles(&["codex@2"]);
        let started = now_ms();
        poll(&mut profiles, DEFAULT, |c| {
            assert!(c.account_id == "first-account" && c.access_token == "first-token");
            Ok(reply(18))
        });
        poll(&mut profiles, "codex@2", |c| {
            assert!(c.account_id == "second-account" && c.access_token == "second-token");
            Ok(reply(79))
        });
        assert!(profiles.begin(started + POLL_MS - 1).is_none());
        let restored = home.profiles(&["codex@2"]);
        for (id, used) in [(DEFAULT, 0.18), ("codex@2", 0.79)] {
            let snap = restored.snapshot(id).unwrap();
            assert_eq!(snap.status, "stale");
            assert_eq!(snap.windows[0].used, used);
            assert_eq!(snap.windows.iter().map(|w| w.id.as_str()).collect::<Vec<_>>(),
                ["primary", "secondary", "spark", "code-review"]);
            assert_eq!(snap.windows[2].group.as_deref(), Some("Spark"));
            assert_eq!(snap.windows[3].group.as_deref(), Some("Code review"));
            let data = fs::read_to_string(home.cache().join(format!("{id}.json"))).unwrap();
            assert!(!data.contains("-token") && !data.contains("-account"));
        }
        home.login(".codex-2", "second-account", "rotated");
        assert!(profiles.request_refresh("codex@2", now_ms()).unwrap());
        poll(&mut profiles, "codex@2", |c| {
            assert!(c.access_token == "rotated" && c.account_id == "second-account");
            Ok(reply(82))
        });
        assert_eq!(profiles.snapshot(DEFAULT).unwrap().windows[0].used, 0.18);
        assert_eq!(profiles.snapshot("codex@2").unwrap().windows[0].used, 0.82);
        home.login(".codex-2", "second-account", "x.eyJleHAiOjF9.x");
        profiles.scan_at(&home.0, &Config::default(), &home.cache());
        let expired = profiles.snapshot("codex@2").unwrap();
        assert!(expired.windows.is_empty() && expired.status == "needsAuth");
    }

    #[test]
    fn absent_default_does_not_block_extras_and_expired_or_missing_auth_never_falls_back() {
        let home = Home::new();
        let path = home.login(".codex-2", "extra", "fresh");
        home.login(".codex-expired", "expired", "x.eyJleHAiOjF9.x"); // exp = 1
        let mut profiles = home.profiles(&["codex@2", "codex@expired"]);
        poll(&mut profiles, DEFAULT, |_| panic!("absent default"));
        poll(&mut profiles, "codex@2", |_| Ok(reply(62)));
        poll(&mut profiles, "codex@expired", |_| panic!("expired token sent"));
        assert_eq!(profiles.snapshot(DEFAULT).unwrap().status, "absent");
        assert_eq!(profiles.snapshot("codex@2").unwrap().windows[0].used, 0.62);
        assert_eq!(profiles.snapshot("codex@expired").unwrap().status, "needsAuth");
        fs::remove_file(path).unwrap();
        profiles.request_refresh("codex@2", now_ms()).unwrap();
        poll(&mut profiles, "codex@2", |_| panic!("missing auth"));
        let empty = profiles.snapshot("codex@2").unwrap();
        assert!(empty.windows.is_empty() && empty.status == "needsAuth");
    }

    #[test]
    fn retry_after_blocks_only_its_profile_even_after_a_toggle_and_restart() {
        let home = Home::new();
        home.login(".codex", "main", "one");
        home.login(".codex-work", "work", "two");
        let mut profiles = home.profiles(&["codex@work"]);
        poll(&mut profiles, DEFAULT, |_| Ok(reply(23)));
        let before = now_ms();
        poll(&mut profiles, "codex@work", |_| Err(LiveErr::RateLimited(900)));
        let until = profiles.snapshot("codex@work").unwrap().backoff_until;
        assert!(until >= before + 900_000);
        assert!(!profiles.request_refresh("codex@work", before).unwrap());
        assert!(profiles.request_refresh(DEFAULT, before).unwrap());
        poll(&mut profiles, DEFAULT, |_| Ok(reply(45)));
        assert_eq!(profiles.snapshot(DEFAULT).unwrap().windows[0].used, 0.45);
        profiles.profile_mut("codex@work").unwrap().set_enabled(false);
        profiles.profile_mut("codex@work").unwrap().set_enabled(true);
        let mut restored = home.profiles(&["codex@work"]);
        assert!(!restored.request_refresh("codex@work", until - 1).unwrap());
        poll(&mut restored, DEFAULT, |_| Ok(reply(71)));
        poll(&mut restored, "codex@work", |_| panic!("restart bypassed backoff"));
        assert_eq!(restored.snapshot("codex@work").unwrap().backoff_until, until);
        assert_eq!(restored.snapshot(DEFAULT).unwrap().backoff_until, 0);
        assert!(restored.request_refresh("codex@work", until).unwrap());
    }

    #[test]
    fn legacy_default_deadline_and_cache_are_never_applied_to_an_extra() {
        let home = Home::new();
        home.login(".codex", "main", "one");
        home.login(".codex-2", "other", "two");
        let mut saved = read_direct(load_credential(&home.0.join(".codex")).as_ref(), true, 0, |_| Ok(reply(12)));
        saved.backoff_until = now_ms() + 120_000;
        fs::create_dir(home.cache()).unwrap();
        fs::write(home.cache().join("codex.json"), serde_json::to_vec(&saved).unwrap()).unwrap();
        let mut profiles = home.profiles(&["codex@2"]);
        let old = profiles.snapshot(DEFAULT).unwrap();
        assert_eq!(old.status, "stale");
        assert_eq!(old.windows[0].used, 0.12);
        assert_eq!(old.backoff_until, saved.backoff_until);
        assert!(!profiles.request_refresh(DEFAULT, now_ms()).unwrap());
        assert!(profiles.request_refresh("codex@2", now_ms()).unwrap());
        assert_eq!(profiles.snapshot("codex@2").unwrap().backoff_until, 0);
    }

    #[test]
    fn disabling_discards_in_flight_readings_but_keeps_both_sign_ins() {
        let home = Home::new();
        let first = home.login(".codex", "main", "one");
        let second = home.login(".codex-work", "work", "two");
        let original = [fs::read(&first).unwrap(), fs::read(&second).unwrap()];
        let mut profiles = home.profiles(&["codex@work"]);
        poll(&mut profiles, DEFAULT, |_| Ok(reply(18)));
        poll(&mut profiles, "codex@work", |_| Ok(reply(79)));
        profiles.request_refresh("codex@work", now_ms()).unwrap();
        let job = profiles.begin(now_ms()).unwrap();
        profiles.profile_mut("codex@work").unwrap().set_enabled(false);
        let late = job.read(|_| Ok(reply(91)), || false);
        profiles.finish(job, late, now_ms());
        assert!(profiles.snapshot("codex@work").unwrap().windows.is_empty());
        assert!(profiles.request_refresh("codex@work", now_ms()).is_err());
        assert!(profiles.begin(now_ms()).is_none());
        let restored = home.profiles(&["codex@work"]);
        assert!(restored.snapshot("codex@work").unwrap().windows.is_empty());
        assert_eq!(restored.snapshot(DEFAULT).unwrap().windows[0].used, 0.18);
        assert!(original == [fs::read(first).unwrap(), fs::read(second).unwrap()]);
    }

    #[test]
    fn changing_the_login_invalidates_disk_and_outstanding_responses() {
        let home = Home::new();
        home.login(".codex-2", "former", "one");
        let mut profiles = home.profiles(&["codex@2"]);
        poll(&mut profiles, DEFAULT, |_| panic!("absent"));
        poll(&mut profiles, "codex@2", |_| Ok(reply(87)));
        profiles.request_refresh("codex@2", now_ms()).unwrap();
        let job = profiles.begin(now_ms()).unwrap();
        home.login(".codex-2", "new", "two");
        assert!(home.profiles(&["codex@2"]).snapshot("codex@2").unwrap().windows.is_empty());
        let late = job.read(|_| Ok(reply(88)), || false);
        profiles.finish(job, late, now_ms());
        assert!(profiles.snapshot("codex@2").unwrap().windows.is_empty());
        poll(&mut profiles, "codex@2", |_| Err(LiveErr::NeedsAuth));
        assert_eq!(profiles.snapshot("codex@2").unwrap().status, "needsAuth");
    }
}
