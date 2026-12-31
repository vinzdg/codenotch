//! Claude profiles. Credentials stay in the official CLI's own folders.
use crate::{config::{ClaudeProfileConfig, Config}, AppState};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};
use tauri::{AppHandle, Emitter, Manager};

#[derive(Clone)]
pub struct Profile {
    pub id: String,
    pub name: String,
    pub dir: PathBuf,
    pub enabled: bool,
    pub address: Option<String>,
    /// `oauthAccount.organizationUuid`: what matches this account to a Claude Desktop cache entry
    pub organization: Option<String>,
}

fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

fn directory(home: &Path, id: &str) -> Option<PathBuf> {
    if id == "default" { Some(home.join(".claude")) }
    else if valid_id(id) { Some(home.join(format!(".claude-{id}"))) }
    else { None }
}

/// Claude Code's own record of the account. The default profile keeps it beside its folder, at
/// `~/.claude.json`; a `CLAUDE_CONFIG_DIR` profile keeps it inside. The Mac's `accountFileURL`.
fn account_file(home: &Path, id: &str, dir: &Path) -> PathBuf {
    if id == "default" { home.join(".claude.json") } else { dir.join(".claude.json") }
}

#[derive(Deserialize)]
struct AccountFile {
    #[serde(rename = "oauthAccount")]
    oauth_account: Option<OauthAccount>,
}

#[derive(Deserialize)]
struct OauthAccount {
    #[serde(rename = "emailAddress")]
    email_address: Option<String>,
    #[serde(rename = "organizationUuid")]
    organization_uuid: Option<String>,
}

/// Who is signed in, and under which organization.
#[derive(Clone, Default, PartialEq, Debug)]
struct SignedIn {
    address: Option<String>,
    organization: Option<String>,
}

type Stamp = (Option<SystemTime>, u64);

/// The file also holds Claude Code's project history and is rewritten often, while the taskbar and
/// the poller ask for profiles every few hundred milliseconds: parse it only when it changes.
static ACCOUNTS: Mutex<BTreeMap<PathBuf, (Stamp, SignedIn)>> = Mutex::new(BTreeMap::new());

/// Only a UUID-shaped organization is kept: it is matched against a URL path segment, so anything
/// else could only ever be a mismatch or something worse.
fn organization_id(raw: Option<String>) -> Option<String> {
    raw.filter(|id| !id.is_empty() && id.len() <= 64 && id.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-'))
}

fn signed_in(path: &Path) -> SignedIn {
    let Ok(meta) = std::fs::metadata(path) else { return SignedIn::default() };
    let stamp = (meta.modified().ok(), meta.len());
    let mut cache = ACCOUNTS.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((seen, account)) = cache.get(path) {
        if *seen == stamp { return account.clone(); }
    }
    let oauth = std::fs::read(path).ok()
        .and_then(|bytes| serde_json::from_slice::<AccountFile>(&bytes).ok())
        .and_then(|file| file.oauth_account);
    let account = oauth.map(|o| SignedIn {
        address: o.email_address.filter(|address| !address.is_empty()),
        organization: organization_id(o.organization_uuid),
    }).unwrap_or_default();
    cache.insert(path.to_path_buf(), (stamp, account.clone()));
    account
}

/// `Gmail` for a gmail.com address, `Acme` for someone@acme.co.uk: the domain, because that is
/// what tells a personal login from a work one. The Mac's `ClaudeProfile.accountLabel`.
fn account_label(address: &str) -> Option<String> {
    let (_, domain) = address.rsplit_once('@')?;
    let first = domain.split('.').next()?;
    if !first.chars().any(char::is_alphabetic) { return None; }
    let mut chars = first.chars();
    let head = chars.next()?;
    Some(head.to_uppercase().chain(chars).collect())
}

/// The Mac's `ClaudeProfile.displayName`: the account's own name once it has signed in, the folder
/// before that.
fn display_name(id: &str, address: Option<&str>) -> String {
    match address.and_then(account_label) {
        Some(label) => format!("Claude {label}"),
        None if id == "default" => "Claude".into(),
        None => format!("Claude ({id})"),
    }
}

/// The Mac's `ClaudeProfile.displayNames`: a lone account is just Claude, and only accounts whose
/// names would collide pay for the whole address.
fn display_names(accounts: &[(String, Option<String>)]) -> Vec<String> {
    if accounts.len() == 1 { return vec!["Claude".into()]; }
    let names: Vec<String> = accounts.iter().map(|(id, address)| display_name(id, address.as_deref())).collect();
    names.iter().zip(accounts).map(|(name, (_, address))| {
        match address {
            Some(address) if names.iter().filter(|other| *other == name).count() > 1 => format!("Claude {address}"),
            _ => name.clone(),
        }
    }).collect()
}

/// `~/.claude` and every `~/.claude-<slug>` Claude Code has signed in to, as the Mac's
/// `ClaudeProfile.discover`: no credential, no account, so a folder whose sign-in never finished
/// is not one.
pub fn profiles_at(home: &Path, cfg: &Config) -> Vec<Profile> {
    let mut ids = vec!["default".to_string()];
    if let Ok(entries) = std::fs::read_dir(home) {
        let mut found: Vec<String> = entries.flatten().filter_map(|e| {
            let name = e.file_name().to_string_lossy().to_string();
            let id = name.strip_prefix(".claude-")?;
            if id == "default" || !valid_id(id) || !e.path().is_dir() || !has_credential(&e.path()) { return None; }
            Some(id.to_string())
        }).collect();
        found.sort();
        ids.extend(found);
    }
    let accounts: Vec<(String, PathBuf, SignedIn)> = ids.into_iter().filter_map(|id| {
        let dir = directory(home, &id)?;
        let account = signed_in(&account_file(home, &id, &dir));
        Some((id, dir, account))
    }).collect();
    let names = display_names(&accounts.iter().map(|(id, _, account)| (id.clone(), account.address.clone())).collect::<Vec<_>>());
    accounts.into_iter().zip(names).map(|((id, dir, account), name)| {
        let enabled = cfg.claude_profiles.iter().find(|p| p.id == id).map(|p| p.enabled).unwrap_or(true);
        Profile { id, name, dir, enabled, address: account.address, organization: account.organization }
    }).collect()
}

pub fn profiles(cfg: &Config) -> Vec<Profile> {
    dirs::home_dir().map(|home| profiles_at(&home, cfg)).unwrap_or_default()
}

fn has_credential(dir: &Path) -> bool {
    [".credentials.json", "credentials.json"].iter().any(|n| dir.join(n).is_file())
}

#[derive(Serialize)]
pub struct AccountView {
    id: String,
    name: String,
    address: Option<String>,
    enabled: bool,
    connected: bool,
    status: String,
    fetched_at: u64,
    backoff_until: u64,
    note: String,
}

#[tauri::command]
pub fn get_claude_accounts(app: AppHandle) -> Vec<AccountView> {
    let st = app.state::<AppState>();
    let profiles = profiles(&st.cfg.lock().unwrap());
    let usage = st.usage.lock().unwrap();
    let mut views: Vec<AccountView> = profiles.into_iter().map(|p| {
        let snap = usage.accounts.iter().find(|s| s.id == p.id);
        // An account with a reading is connected even without a credential file of its own: Claude
        // Desktop's cache answers for it, live or (Desktop closed) as its last known numbers. When
        // nothing can read it the status is needsAuth, and Sign in comes back with it.
        let reading = snap.is_some_and(|s| matches!(s.status.as_str(), "ok" | "stale"));
        AccountView { connected: has_credential(&p.dir) || reading, status: snap.map(|s| s.status.clone()).unwrap_or_else(|| "needsAuth".into()),
            fetched_at: snap.map(|s| s.fetched_at).unwrap_or(0),
            backoff_until: snap.map(|s| s.backoff_until).unwrap_or(0), note: snap.map(|s| s.note.clone()).unwrap_or_default(),
            id: p.id, name: p.name, address: p.address, enabled: p.enabled }
    }).collect();
    // An account being added has no credential yet, so it is listed only while its sign-in runs.
    let auth = crate::claude_auth::state();
    if let Some(id) = auth.profile_id.filter(|id| auth.busy && !views.iter().any(|v| &v.id == id)) {
        views.push(AccountView { name: display_name(&id, None), id, address: None, enabled: true, connected: false,
            status: "needsAuth".into(), fetched_at: 0, backoff_until: 0, note: String::new() });
    }
    views
}

/// A new account's folder, numbered from 2 so it reads as the second account until its sign-in
/// gives it a name.
fn next_id(home: &Path, cfg: &Config) -> String {
    (2u32..).map(|n| n.to_string())
        .find(|id| !cfg.claude_profiles.iter().any(|p| &p.id == id) && directory(home, id).is_some_and(|dir| !dir.exists()))
        .unwrap_or_default()
}

/// Long enough to sign in through a browser, short enough that an abandoned account goes away.
const NEW_ACCOUNT_SIGN_IN: Duration = Duration::from_secs(5 * 60);

/// Makes the next account's folder and opens Claude Code's sign-in in it. A sign-in that does not
/// finish, in time or at all, takes the folder with it.
#[tauri::command]
pub fn add_claude_account(app: AppHandle) -> Result<String, String> {
    let home = dirs::home_dir().ok_or("Home directory unavailable")?;
    let id = next_id(&home, &app.state::<AppState>().cfg.lock().unwrap());
    let dir = directory(&home, &id).ok_or("Unable to create the account folder")?;
    std::fs::create_dir(&dir).map_err(|_| "Unable to create the account folder")?;
    let handle = app.clone();
    let folder = dir.clone();
    let started = crate::claude_auth::start_profile_login_within(&dir, &id, NEW_ACCOUNT_SIGN_IN, move |_| {
        if !has_credential(&folder) { let _ = std::fs::remove_dir_all(&folder); }
        changed(&handle);
    });
    if let Err(e) = started {
        let _ = std::fs::remove_dir(&dir); // only the newly-created, still-empty directory
        return Err(e);
    }
    changed(&app);
    Ok(id)
}

#[tauri::command]
pub fn set_claude_account_enabled(app: AppHandle, id: String, enabled: bool) -> Result<(), String> {
    let st = app.state::<AppState>();
    let mut cfg = st.cfg.lock().unwrap();
    let profile = profiles(&cfg).into_iter().find(|p| p.id == id).ok_or("Unknown Claude account")?;
    let mut next = cfg.clone();
    if let Some(p) = next.claude_profiles.iter_mut().find(|p| p.id == id) { p.enabled = enabled; }
    else { next.claude_profiles.push(ClaudeProfileConfig { id, name: profile.name, enabled }); }
    crate::config::save_checked(&next)?;
    *cfg = next;
    drop(cfg);
    changed(&app);
    Ok(())
}

#[tauri::command]
pub fn connect_claude_account(app: AppHandle, id: String) -> Result<(), String> {
    let cfg = app.state::<AppState>().cfg.lock().unwrap().clone();
    let p = profiles(&cfg).into_iter().find(|p| p.id == id).ok_or("Unknown Claude account")?;
    crate::claude_auth::start_profile_login(&p.dir, &p.id)
}

/// Takes an added account away: out of the config and, with it, its `~/.claude-<id>` folder,
/// where Claude Code keeps that account's sign-in. Allowed whether it is switched on or off. The
/// main account is `~/.claude`, Claude Code's own home, and is never deleted from here.
#[tauri::command]
pub fn remove_claude_account(app: AppHandle, id: String) -> Result<(), String> {
    if id == "default" { return Err("The main Claude account cannot be removed".into()); }
    if !valid_id(&id) { return Err("Unknown Claude account".into()); }
    let auth = crate::claude_auth::state();
    if auth.busy && auth.profile_id.as_deref() == Some(id.as_str()) {
        return Err("This account is signing in; finish or cancel that first".into());
    }
    let home = dirs::home_dir().ok_or("Home directory unavailable")?;
    let dir = directory(&home, &id).ok_or("Unknown Claude account")?;
    remove_profile_dir(&dir)?;
    let st = app.state::<AppState>();
    let mut cfg = st.cfg.lock().unwrap();
    if cfg.claude_profiles.iter().any(|p| p.id == id) {
        let mut next = cfg.clone();
        next.claude_profiles.retain(|p| p.id != id);
        crate::config::save_checked(&next)?;
        *cfg = next;
    }
    drop(cfg);
    changed(&app);
    Ok(())
}

/// A link (or junction) in place of the folder is unlinked, never followed into.
fn remove_profile_dir(dir: &Path) -> Result<(), String> {
    let failed = |_| String::from("Unable to remove the account folder");
    match std::fs::symlink_metadata(dir) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(failed(e)),
        Ok(meta) if meta.file_type().is_symlink() => std::fs::remove_dir(dir).or_else(|_| std::fs::remove_file(dir)).map_err(failed),
        Ok(meta) if meta.is_dir() => std::fs::remove_dir_all(dir).map_err(failed),
        Ok(_) => Err("Unable to remove the account folder".into()),
    }
}

fn changed(app: &AppHandle) {
    crate::usage::request_refresh();
    let _ = app.emit("claude_accounts_changed", ());
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn removing_a_profile_folder_takes_its_sign_in_and_tolerates_it_being_gone() {
        let dir = std::env::temp_dir().join(format!("codenotch-claude-remove-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("projects")).unwrap();
        std::fs::write(dir.join(".credentials.json"), "{}").unwrap();
        remove_profile_dir(&dir).unwrap();
        assert!(!dir.exists());
        remove_profile_dir(&dir).unwrap();
    }
    #[test]
    fn profile_paths_cannot_escape_home() {
        let home = Path::new("/fixture");
        for id in ["../secret", "/tmp/x", "work/other", "work\\other", "", "."] { assert!(directory(home, id).is_none()); }
        assert_eq!(directory(home, "work-2").unwrap(), home.join(".claude-work-2"));
    }
    #[test]
    fn only_folders_claude_code_has_signed_in_to_are_accounts() {
        let home = std::env::temp_dir().join(format!("codenotch-profiles-{}", std::process::id()));
        for (folder, signed_in) in [(".claude-work", true), (".claude-2", false), (".claude-mem", false)] {
            std::fs::create_dir_all(home.join(folder)).unwrap();
            if signed_in { std::fs::write(home.join(folder).join(".credentials.json"), "{}").unwrap(); }
        }
        let mut cfg = Config::default();
        cfg.claude_profiles.push(ClaudeProfileConfig { id:"2".into(), name:String::new(), enabled:true });
        cfg.claude_profiles.push(ClaudeProfileConfig { id:"work".into(), name:String::new(), enabled:false });
        let items = profiles_at(&home, &cfg);
        let _ = std::fs::remove_dir_all(&home);
        assert_eq!(items.iter().map(|p| p.id.as_str()).collect::<Vec<_>>(), ["default", "work"]);
        assert_eq!((items[0].name.as_str(), items[1].name.as_str()), ("Claude", "Claude (work)"));
        assert!(!items[1].enabled);
        assert_eq!(profiles_at(Path::new("/codenotch-nonexistent-fixture"), &cfg)[0].name, "Claude");
    }
    #[test]
    fn the_default_account_file_sits_beside_its_folder_and_the_others_inside() {
        let home = Path::new("/fixture");
        assert_eq!(account_file(home, "default", &home.join(".claude")), home.join(".claude.json"));
        assert_eq!(account_file(home, "work", &home.join(".claude-work")), home.join(".claude-work").join(".claude.json"));
    }
    #[test]
    fn the_account_file_names_the_address_and_a_uuid_shaped_organization() {
        let dir = std::env::temp_dir().join(format!("codenotch-account-file-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join(".claude.json");
        std::fs::write(&file, r#"{"oauthAccount":{"emailAddress":"me@acme.com","organizationUuid":"11111111-2222-3333-4444-555555555555"}}"#).unwrap();
        assert_eq!(signed_in(&file), SignedIn { address: Some("me@acme.com".into()),
            organization: Some("11111111-2222-3333-4444-555555555555".into()) });
        std::fs::write(&file, r#"{"oauthAccount":{"emailAddress":"me@acme.com","organizationUuid":"../usage?x"}}"#).unwrap();
        assert_eq!(signed_in(&file).organization, None, "only a UUID is matched against a cache URL");
        std::fs::write(&file, r#"{"projects":{}}"#).unwrap();
        assert_eq!(signed_in(&file), SignedIn::default(), "a token-only install records no account");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn names_come_from_the_signed_in_domain_as_on_the_mac() {
        assert_eq!(account_label("me@gmail.com").as_deref(), Some("Gmail"));
        assert_eq!(account_label("me@acme.co.uk").as_deref(), Some("Acme"));
        for unusable in ["no-at-sign", "me@", "me@.com", "me@1.com", "me@-.com"] { assert_eq!(account_label(unusable), None, "{unusable}"); }
        let named = |accounts: &[(&str, Option<&str>)]| display_names(&accounts.iter()
            .map(|(id, address)| (id.to_string(), address.map(Into::into))).collect::<Vec<_>>());
        assert_eq!(named(&[("default", Some("me@gmail.com"))]), ["Claude"]);
        assert_eq!(named(&[("default", Some("me@gmail.com")), ("work", Some("me@acme.com"))]), ["Claude Gmail", "Claude Acme"]);
        assert_eq!(named(&[("default", None), ("2", None)]), ["Claude", "Claude (2)"]);
        assert_eq!(named(&[("default", Some("a@gmail.com")), ("2", Some("b@gmail.com")), ("3", None)]),
            ["Claude a@gmail.com", "Claude b@gmail.com", "Claude (3)"]);
    }
    #[test]
    fn a_new_account_takes_the_next_free_number() {
        let mut cfg = Config::default();
        let home = Path::new("/codenotch-nonexistent-fixture");
        assert_eq!(next_id(home, &cfg), "2");
        cfg.claude_profiles.push(ClaudeProfileConfig { id:"2".into(), name:String::new(), enabled:true });
        assert_eq!(next_id(home, &cfg), "3");
    }
}
