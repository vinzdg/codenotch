//! What the work of the last 30 days would have cost at API prices, per account.
//!
//! Read from the logs the command-line tools keep on this machine, numbers only:
//!   - Claude Code: `<account>/projects/**/*.jsonl`, the `message.usage` of every assistant line.
//!     The same turn is written more than once (streamed, resumed, forked), so turns are counted by
//!     message and request id across all of an account's files, the last copy winning.
//!   - Codex: `~/.codex/sessions` and `archived_sessions`, the `last_token_usage` of every
//!     `token_count` event, priced as the model its `turn_context` named.
//!
//! It is an estimate and shown as one: a subscription is not billed by the token. Prices are
//! OpenRouter's public list, as on the Mac, fetched once a day while this is on, and until the first
//! time the list this build came with. A model on neither has no price, and the card says the sum is
//! short rather than guess from a model with a similar name.

use std::collections::{HashMap, HashSet};
use std::io::{BufRead, BufReader, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

use chrono::{DateTime, Local, NaiveDate};
use serde_json::{json, Value};
use tauri::{AppHandle, Emitter, Manager};

use crate::{applog, config, AppState};

const DAYS: usize = 30;
const POLL_SECS: u64 = 60;
const PRICES_URL: &str = "https://openrouter.ai/api/v1/models";
const PRICES_EVERY: i64 = 24 * 3600;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Tokens {
    input: u64,
    output: u64,
    read: u64,
    write: u64,
    /// Written to the one-hour cache, which costs twice the input price rather than 1.25 times it
    write_long: u64,
}

impl Tokens {
    fn all(&self) -> u64 {
        self.input + self.output + self.read + self.write + self.write_long
    }
}

struct Turn {
    at: i64,
    model: u16,
    tokens: Tokens,
}

#[derive(Clone, Copy, PartialEq)]
enum Tool {
    Claude,
    Codex,
}

/// One log, read as far as its last whole line.
#[derive(Default)]
struct Log {
    size: u64,
    changed: Option<SystemTime>,
    offset: u64,
    turns: HashMap<u64, Turn>,
    model: Option<u16>,
    total: u64,
}

#[derive(Default)]
struct Reader {
    logs: HashMap<PathBuf, Log>,
    models: Vec<String>,
}

fn hash(parts: &[&str]) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    parts.hash(&mut h);
    h.finish()
}

fn num(v: &Value, key: &str) -> u64 {
    v.get(key).and_then(Value::as_u64).unwrap_or(0)
}

fn seconds(v: &Value) -> Option<i64> {
    DateTime::parse_from_rfc3339(v.get("timestamp")?.as_str()?).ok().map(|t| t.timestamp())
}

fn model_index(models: &mut Vec<String>, name: &str) -> u16 {
    let at = models.iter().position(|m| m == name).unwrap_or_else(|| {
        models.push(name.to_string());
        models.len() - 1
    });
    at.min(u16::MAX as usize) as u16
}

fn claude_line(line: &str, log: &mut Log, models: &mut Vec<String>) -> Option<()> {
    if !line.contains("\"usage\"") {
        return None;
    }
    let row: Value = serde_json::from_str(line).ok()?;
    if row.get("type")?.as_str()? != "assistant" {
        return None;
    }
    let message = row.get("message")?;
    let (usage, model) = (message.get("usage")?, message.get("model")?.as_str()?);
    if model.starts_with('<') {
        return None; // "<synthetic>": the tool's own notices
    }
    let text = |v: &Value, key: &str| v.get(key).and_then(Value::as_str).unwrap_or("").to_string();
    let (message_id, request) = (text(message, "id"), text(&row, "requestId"));
    let key = if message_id.is_empty() { hash(&[&text(&row, "uuid")]) } else { hash(&[&message_id, &request]) };
    let written = num(usage, "cache_creation_input_tokens");
    let write_long = usage.get("cache_creation").map(|c| num(c, "ephemeral_1h_input_tokens")).unwrap_or(0).min(written);
    let turn = Turn {
        at: seconds(&row)?,
        model: model_index(models, model),
        tokens: Tokens {
            input: num(usage, "input_tokens"),
            output: num(usage, "output_tokens"),
            read: num(usage, "cache_read_input_tokens"),
            write: written - write_long,
            write_long,
        },
    };
    log.turns.insert(key, turn);
    Some(())
}

fn codex_line(line: &str, log: &mut Log, models: &mut Vec<String>) -> Option<()> {
    if line.contains("\"turn_context\"") {
        let row: Value = serde_json::from_str(line).ok()?;
        if row.get("type")?.as_str()? == "turn_context" {
            log.model = Some(model_index(models, row.get("payload")?.get("model")?.as_str()?));
        }
        return None;
    }
    if !line.contains("\"token_count\"") {
        return None;
    }
    let row: Value = serde_json::from_str(line).ok()?;
    let payload = row.get("payload")?;
    if payload.get("type")?.as_str()? != "token_count" {
        return None;
    }
    let info = payload.get("info")?;
    let last = info.get("last_token_usage")?;
    let total = info.get("total_token_usage").map(|t| num(t, "total_tokens")).unwrap_or(0);
    if total != 0 && total == log.total {
        return None; // the same count, reported again with new rate limits
    }
    log.total = total;
    let at = seconds(&row)?;
    let input = num(last, "input_tokens");
    let read = num(last, "cached_input_tokens").min(input);
    let turn = Turn {
        at,
        model: log.model.unwrap_or_else(|| model_index(models, "")),
        tokens: Tokens { input: input - read, output: num(last, "output_tokens"), read, ..Default::default() },
    };
    log.turns.insert(hash(&[&at.to_string(), &total.to_string(), &input.to_string()]), turn);
    Some(())
}

fn walk(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        // file_type does not follow links, so a link back up the tree cannot send this round in circles
        match entry.file_type() {
            Ok(t) if t.is_dir() => walk(&path, out),
            Ok(t) if t.is_file() && path.extension().is_some_and(|e| e == "jsonl") => out.push(path),
            _ => {}
        }
    }
}

impl Reader {
    /// Reads what was added to one log since last time.
    fn read(&mut self, tool: Tool, path: &Path) -> std::io::Result<()> {
        let meta = std::fs::metadata(path)?;
        let (size, changed) = (meta.len(), meta.modified().ok());
        let log = self.logs.entry(path.to_path_buf()).or_default();
        if log.size == size && log.changed == changed {
            return Ok(());
        }
        if size < log.offset {
            *log = Log::default(); // rewritten, not added to
        }
        let mut file = std::fs::File::open(path)?;
        file.seek(SeekFrom::Start(log.offset))?;
        let mut lines = BufReader::with_capacity(1 << 18, file);
        let mut line = Vec::new();
        loop {
            line.clear();
            let read = lines.read_until(b'\n', &mut line)?;
            if read == 0 || line.last() != Some(&b'\n') {
                break; // the last line may be half written; it is read whole next time
            }
            log.offset += read as u64;
            let text = String::from_utf8_lossy(&line);
            let _ = match tool {
                Tool::Claude => claude_line(&text, log, &mut self.models),
                Tool::Codex => codex_line(&text, log, &mut self.models),
            };
        }
        log.size = size;
        log.changed = changed;
        Ok(())
    }

    fn account(&mut self, tool: Tool, roots: &[PathBuf], prices: &Prices, today: NaiveDate) -> Option<Value> {
        let mut paths = Vec::new();
        roots.iter().for_each(|root| walk(root, &mut paths));
        let oldest = SystemTime::now() - Duration::from_secs((DAYS as u64 + 1) * 24 * 3600);
        paths.retain(|p| std::fs::metadata(p).and_then(|m| m.modified()).is_ok_and(|t| t >= oldest));
        for path in &paths {
            let _ = self.read(tool, path);
        }
        // Files that are gone or have aged out, of this account only
        self.logs.retain(|p, _| !roots.iter().any(|r| p.starts_with(r)) || paths.contains(p));

        let mut days = vec![(0.0f64, 0u64); DAYS];
        let (mut seen, mut unpriced) = (HashSet::new(), false);
        for path in &paths {
            let Some(log) = self.logs.get(path) else { continue };
            for (key, turn) in &log.turns {
                let Some(at) = DateTime::from_timestamp(turn.at, 0) else { continue };
                let age = (today - at.with_timezone(&Local).date_naive()).num_days();
                if !(0..DAYS as i64).contains(&age) || turn.tokens.all() == 0 || !seen.insert(*key) {
                    continue;
                }
                let day = &mut days[age as usize];
                day.1 += turn.tokens.all();
                match prices.usd(&self.models[turn.model as usize], &turn.tokens) {
                    Some(usd) => day.0 += usd,
                    None => unpriced = true,
                }
            }
        }
        if seen.is_empty() {
            return None;
        }
        // To a millionth: the turns are summed in no fixed order, and the last bits of that are not news
        let days: Vec<Value> = days.iter().map(|(usd, tokens)| json!({ "usd": (usd * 1e6).round() / 1e6, "tokens": tokens })).collect();
        Some(json!({ "days": days, "unpriced": unpriced }))
    }
}

/// USD per million tokens: input, output, cache read, cache write.
struct Prices {
    list: HashMap<String, [f64; 4]>,
    updated: i64,
}

/// "claude-opus-5.6[1m]" and "claude-opus-5-6-20261101" are both "claude-opus-5-6".
fn plain_model(name: &str) -> String {
    let name = name.rsplit('/').next().unwrap_or(name).to_ascii_lowercase().replace('.', "-");
    let name = name.split('[').next().unwrap_or("");
    let digits = |s: &str, n: usize| s.len() == n && s.bytes().all(|b| b.is_ascii_digit());
    let parts: Vec<&str> = name.split('-').collect();
    let n = parts.len();
    if n > 3 && digits(parts[n - 3], 4) && digits(parts[n - 2], 2) && digits(parts[n - 1], 2) {
        return parts[..n - 3].join("-");
    }
    if n > 1 && digits(parts[n - 1], 8) {
        return parts[..n - 1].join("-");
    }
    name.to_string()
}

impl Prices {
    fn shipped() -> Self {
        Self::parse(include_str!("../prices.json")).unwrap_or(Self { list: HashMap::new(), updated: 0 })
    }

    fn parse(text: &str) -> Option<Self> {
        let root: Value = serde_json::from_str(text).ok()?;
        let list = root.get("prices")?.as_object()?.iter().filter_map(|(model, p)| {
            let p: Vec<f64> = p.as_array()?.iter().filter_map(Value::as_f64).collect();
            Some((model.clone(), <[f64; 4]>::try_from(p).ok()?))
        });
        Some(Self { list: list.collect(), updated: root.get("updated").and_then(Value::as_i64).unwrap_or(0) })
    }

    fn path() -> PathBuf {
        config::config_path().with_file_name("prices.json")
    }

    fn load() -> Self {
        let mut prices = Self::shipped();
        if let Some(saved) = std::fs::read_to_string(Self::path()).ok().and_then(|t| Self::parse(&t)) {
            prices.updated = saved.updated;
            prices.list.extend(saved.list);
        }
        prices
    }

    fn merge_openrouter(&mut self, reply: &Value) -> usize {
        let Some(models) = reply.get("data").and_then(Value::as_array) else { return 0 };
        let mut found = 0;
        for model in models {
            let Some(id) = model.get("id").and_then(Value::as_str) else { continue };
            // ":free", ":batch" and the like are other offers of the same model
            if id.contains(':') || !(id.starts_with("anthropic/") || id.starts_with("openai/")) {
                continue;
            }
            let price = |key: &str| -> Option<f64> {
                let v = model.get("pricing")?.get(key)?;
                let per_token = v.as_f64().or_else(|| v.as_str()?.parse().ok())?;
                (per_token.is_finite() && per_token > 0.0).then_some(per_token * 1e6)
            };
            let (Some(input), Some(output)) = (price("prompt"), price("completion")) else { continue };
            let p = [input, output, price("input_cache_read").unwrap_or(input), price("input_cache_write").unwrap_or(input)];
            self.list.insert(plain_model(id), p);
            found += 1;
        }
        found
    }

    fn refresh(&mut self) -> Result<usize, String> {
        let agent = ureq::AgentBuilder::new().timeout(Duration::from_secs(20)).build();
        let reply: Value = agent.get(PRICES_URL).call().map_err(|e| e.to_string())?.into_json().map_err(|e| e.to_string())?;
        let found = self.merge_openrouter(&reply);
        if found == 0 {
            return Err("no prices in the reply".into());
        }
        self.updated = Local::now().timestamp();
        if let Ok(text) = serde_json::to_vec_pretty(&json!({ "updated": self.updated, "prices": self.list })) {
            let _ = config::write_atomic(&Self::path(), &text);
        }
        Ok(found)
    }

    fn usd(&self, model: &str, t: &Tokens) -> Option<f64> {
        let [input, output, read, write] = *self.list.get(&plain_model(model))?;
        let sum = t.input as f64 * input + t.output as f64 * output + t.read as f64 * read + t.write as f64 * write
            + t.write_long as f64 * input * 2.0;
        Some(sum / 1e6)
    }
}

static LAST: Mutex<Value> = Mutex::new(Value::Null);
static WAKE: AtomicBool = AtomicBool::new(false);

fn publish(app: &AppHandle, value: Value) {
    *LAST.lock().unwrap() = value.clone();
    let _ = app.emit("costs", value);
}

fn enabled(app: &AppHandle) -> bool {
    app.state::<AppState>().cfg.lock().unwrap().show_costs
}

/// The cells' own ids: `claude`, `claude@work`, `codex`.
fn accounts(app: &AppHandle) -> Vec<(String, Tool, Vec<PathBuf>)> {
    let cfg = app.state::<AppState>().cfg.lock().unwrap().clone();
    let mut out: Vec<_> = crate::claude_accounts::profiles(&cfg)
        .into_iter()
        .filter(|p| p.enabled)
        .map(|p| (if p.id == "default" { "claude".into() } else { format!("claude@{}", p.id) }, Tool::Claude, vec![p.dir.join("projects")]))
        .collect();
    if let Some(home) = dirs::home_dir() {
        let codex = home.join(".codex");
        out.push(("codex".into(), Tool::Codex, vec![codex.join("sessions"), codex.join("archived_sessions")]));
    }
    out
}

pub fn start(app: AppHandle) {
    std::thread::spawn(move || {
        let mut work: Option<(Reader, Prices)> = None;
        let mut try_prices_at = 0;
        loop {
            if enabled(&app) {
                let (reader, prices) = work.get_or_insert_with(|| (Reader::default(), Prices::load()));
                let read = |reader: &mut Reader, prices: &Prices| {
                    let today = Local::now().date_naive();
                    let found = accounts(&app).into_iter().filter_map(|(id, tool, roots)| Some((id, reader.account(tool, &roots, prices, today)?)));
                    Value::Object(found.collect())
                };
                let mut value = read(reader, prices);
                let now = Local::now().timestamp();
                if now - prices.updated > PRICES_EVERY && now >= try_prices_at {
                    publish(&app, value.clone()); // the figures first; the list can take its time
                    match prices.refresh() {
                        Ok(n) => {
                            applog(&format!("costs: {n} prices updated"));
                            value = read(reader, prices);
                        }
                        Err(e) => {
                            try_prices_at = now + 3600;
                            applog(&format!("costs: prices not updated: {e}"));
                        }
                    }
                }
                if enabled(&app) && *LAST.lock().unwrap() != value {
                    publish(&app, value);
                }
            } else if work.take().is_some() {
                publish(&app, Value::Null);
            }
            for _ in 0..POLL_SECS {
                if WAKE.swap(false, Ordering::Relaxed) {
                    break;
                }
                std::thread::sleep(Duration::from_secs(1));
            }
        }
    });
}

#[tauri::command]
pub fn get_costs() -> Value {
    LAST.lock().unwrap().clone()
}

#[tauri::command]
pub fn get_show_costs(app: AppHandle) -> bool {
    enabled(&app)
}

#[tauri::command]
pub fn set_show_costs(app: AppHandle, on: bool) -> bool {
    {
        let st = app.state::<AppState>();
        let mut c = st.cfg.lock().unwrap();
        c.show_costs = on;
        config::save(&c);
    }
    WAKE.store(true, Ordering::Relaxed);
    let _ = app.emit("show_costs", on);
    on
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Dir(PathBuf);
    impl Dir {
        fn new(name: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("codenotch-costs-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
        fn write(&self, name: &str, text: &str) -> PathBuf {
            let path = self.0.join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, text).unwrap();
            path
        }
    }
    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn at(days_ago: i64) -> String {
        (Local::now() - chrono::Duration::days(days_ago)).to_rfc3339()
    }

    fn turn(id: &str, output: u64, days_ago: i64, model: &str) -> String {
        json!({"type":"assistant","timestamp":at(days_ago),"requestId":format!("r-{id}"),"message":{"id":id,"model":model,"usage":{
            "input_tokens":1000,"output_tokens":output,"cache_read_input_tokens":10_000,"cache_creation_input_tokens":300,
            "cache_creation":{"ephemeral_1h_input_tokens":100}}}})
        .to_string()
            + "\n"
    }

    fn prices() -> Prices {
        Prices { list: HashMap::from([("claude-opus-5-6".into(), [4.0, 20.0, 0.2, 5.0]), ("gpt-6-3-astra".into(), [8.0, 40.0, 0.4, 10.0])]), updated: 0 }
    }

    fn day(value: &Value, ago: usize) -> (f64, u64) {
        let d = &value["days"][ago];
        (d["usd"].as_f64().unwrap(), d["tokens"].as_u64().unwrap())
    }

    fn close(a: f64, b: f64) {
        assert!((a - b).abs() < 1e-9, "{a} is not {b}");
    }

    const TURN: f64 = (1000.0 * 4.0 + 1000.0 * 20.0 + 10_000.0 * 0.2 + 200.0 * 5.0 + 100.0 * 8.0) / 1e6;

    #[test]
    fn a_turn_counts_once_however_often_it_was_written() {
        let dir = Dir::new("once");
        // Streamed twice in one file, and copied into another by a resumed session
        dir.write("a/1.jsonl", &(turn("m1", 5, 0, "claude-opus-5-6") + &turn("m1", 1000, 0, "claude-opus-5-6") + "not \"usage\" json\n"));
        dir.write("a/2.jsonl", &turn("m1", 1000, 0, "claude-opus-5-6"));
        dir.write("a/1/subagents/agent.jsonl", &turn("m2", 1000, 3, "claude-opus-5-6-20261101"));
        let value = Reader::default().account(Tool::Claude, std::slice::from_ref(&dir.0), &prices(), Local::now().date_naive()).unwrap();
        close(day(&value, 0).0, TURN);
        assert_eq!(day(&value, 0).1, 12_300);
        close(day(&value, 3).0, TURN);
        assert_eq!(value["unpriced"], false);
    }

    #[test]
    fn a_log_is_read_on_from_its_last_whole_line() {
        let dir = Dir::new("append");
        let (first, second) = (turn("m1", 1000, 0, "claude-opus-5-6"), turn("m2", 1000, 0, "claude-opus-5-6"));
        let (head, tail) = second.split_at(60);
        let path = dir.write("s.jsonl", &format!("{first}{head}"));
        let mut reader = Reader::default();
        let today = |reader: &mut Reader| day(&reader.account(Tool::Claude, std::slice::from_ref(&dir.0), &prices(), Local::now().date_naive()).unwrap(), 0).0;
        close(today(&mut reader), TURN);
        use std::io::Write;
        std::fs::OpenOptions::new().append(true).open(&path).unwrap().write_all(tail.as_bytes()).unwrap();
        close(today(&mut reader), 2.0 * TURN);
        std::fs::write(&path, &first).unwrap();
        close(today(&mut reader), TURN);
    }

    #[test]
    fn a_model_without_a_price_is_said_not_guessed() {
        let dir = Dir::new("unpriced");
        dir.write("s.jsonl", &(turn("m1", 1000, 0, "claude-opus-5-6-turbo") + &turn("m2", 1000, 0, "<synthetic>") + &turn("m3", 1000, 45, "claude-opus-5-6")));
        let value = Reader::default().account(Tool::Claude, std::slice::from_ref(&dir.0), &prices(), Local::now().date_naive()).unwrap();
        assert_eq!((day(&value, 0), &value["unpriced"]), ((0.0, 12_300), &json!(true)));
        assert!(Reader::default().account(Tool::Claude, &[dir.0.join("none")], &prices(), Local::now().date_naive()).is_none());
    }

    #[test]
    fn codex_counts_each_event_once_at_its_turns_model() {
        let dir = Dir::new("codex");
        let count = |total: u64, ago: i64| {
            json!({"timestamp":at(ago),"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":total},
                "last_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100}}}}).to_string() + "\n"
        };
        let context = json!({"timestamp":at(0),"type":"turn_context","payload":{"model":"gpt-6.3-astra"}}).to_string() + "\n";
        dir.write("2026/12/28/rollout-1.jsonl", &(context + &count(1100, 1) + &count(1100, 0) + &count(2200, 0)));
        let value = Reader::default().account(Tool::Codex, std::slice::from_ref(&dir.0), &prices(), Local::now().date_naive()).unwrap();
        let one = (600.0 * 8.0 + 400.0 * 0.4 + 100.0 * 40.0) / 1e6;
        close(day(&value, 0).0, one);
        close(day(&value, 1).0, one);
        assert_eq!(day(&value, 0).1, 1100);
    }

    #[test]
    fn names_lose_their_dates_and_nothing_else() {
        for (name, plain) in [("anthropic/claude-opus-5.6", "claude-opus-5-6"), ("claude-opus-5-6[1m]", "claude-opus-5-6"),
            ("claude-haiku-4-5-20251001", "claude-haiku-4-5"), ("gpt-5.4-2026-03-05", "gpt-5-4"), ("gpt-5", "gpt-5"), ("gpt-5.4-mini", "gpt-5-4-mini")] {
            assert_eq!(plain_model(name), plain);
        }
    }

    #[test]
    fn openrouters_list_replaces_the_shipped_one_where_it_has_a_price() {
        let mut p = Prices::shipped();
        assert!(p.list.len() > 20 && p.list.values().all(|v| v.iter().all(|n| *n > 0.0)));
        let reply = json!({"data":[
            {"id":"anthropic/claude-opus-5.6","pricing":{"prompt":"0.000003","completion":"0.000015","input_cache_read":"0.0000003","input_cache_write":"0.00000375"}},
            {"id":"openai/gpt-9","pricing":{"prompt":"0.000001","completion":"0.000002"}},
            {"id":"anthropic/claude-opus-5.6:free","pricing":{"prompt":"0","completion":"0"}},
            {"id":"other/model","pricing":{"prompt":"1","completion":"1"}}]});
        assert_eq!(p.merge_openrouter(&reply), 2);
        let near = |a: [f64; 4], b: [f64; 4]| a.iter().zip(b).for_each(|(a, b)| close(*a, b));
        near(p.list["claude-opus-5-6"], [3.0, 15.0, 0.3, 3.75]);
        near(p.list["gpt-9"], [1.0, 2.0, 1.0, 1.0]);
    }
}
