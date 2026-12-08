//! Claude's own limits, read out of Claude Desktop's HTTP cache. The Windows port of the Mac's
//! `ClaudeDesktopUsageCache` (Sources/Providers/ClaudeDesktopUsageCache.swift), kept to the same
//! bounds and the same reasoning.
//!
//! Claude Desktop is Chromium, so its `GET /api/organizations/<id>/usage` -- the very response its
//! own usage panel draws -- lands in a Simple Cache entry on disk, and this reads that entry. No
//! token, no cookie, no request to Anthropic, no subprocess, and no write of any kind. If Desktop is
//! absent, closed, has no cache, or the entry is unreadable, this returns None and the caller falls
//! back to the path it already had.
//!
//! Finding the entry means looking at its neighbours, and the *amount* looked at is the point: of
//! every other file in that directory this reads the first few bytes -- enough for the cached URL
//! and no further. A body is only ever decompressed for an entry whose URL is a usage endpoint.
//! Nothing else in Claude Desktop's cache is opened, read, or decoded.
//!
//! A general Simple Cache reader would parse the index, both stream trailers and the pickled
//! `HttpResponseInfo`. None of that is needed to answer one question about one entry, and every
//! part of it is a way to break when Chromium's private format shifts. So this reads only what it
//! must: the file header (for the key), the body at the offset that header implies, and -- for the
//! timestamp -- the `date:` line, found by looking for it rather than by walking a pickle. Every
//! step is bounded, and every failure is None.
//!
//! The Mac also reads the reset-credit block (`cedar_ember`) out of these entries. The Windows card
//! has no such feature, so it is left out here rather than parsed for nothing.

use crate::usage::LimitWindow;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

// Every one of these bounds work on a directory this app does not own and cannot predict the size
// of -- a month-old cache holds thousands of entries. They are deliberately not preferences: nobody
// could know what to set them to, and a wrong value is a hang.

/// `SimpleFileHeader` is a 64-bit magic and three 32-bit fields -- and then four bytes of padding,
/// because Chromium writes the C++ struct out verbatim and its 64-bit member aligns it to 8.
/// Getting that padding wrong lands four bytes inside the key.
const HEADER_BYTES: usize = 24;
/// `kSimpleInitialMagicNumber`: what says this is a Simple Cache entry at all, which is why
/// unrelated files in the directory cost nothing.
const ENTRY_MAGIC: u64 = 0xfcfb_6d1b_a772_5c30;
/// The frame magic every zstd stream starts with, checked before the decoder is handed anything.
const ZSTD_MAGIC: [u8; 4] = [0x28, 0xb5, 0x2f, 0xfd];
/// Entries larger than this are skipped without being read. A usage response is ~4 kB on disk, so
/// this is orders of magnitude of headroom and still refuses the multi-megabyte asset entries.
const MAX_ENTRY_BYTES: u64 = 512 * 1024;
/// How many entries a scan will look inside, newest first. The usage entry is rewritten every time
/// Desktop refreshes, so it is usually among the most recently modified -- but not right after
/// Desktop starts: it then rewrites a thousand or so entries of its own (observed: 1,051, putting a
/// usage entry written seconds earlier at place 444, past the Mac's 400). A look costs the header
/// and the key, a few hundred bytes, and a full scan runs at most every `DESKTOP_RESCAN_MS`.
/// Needing to go past this still means the directory is nothing like what is expected.
const MAX_ENTRIES_EXAMINED: usize = 4000;
/// A key longer than this is not one of ours, and reading it would be the one unbounded read in
/// here. Chromium's own limit is far lower.
const MAX_KEY_BYTES: usize = 8 * 1024;
/// Cap on the decompressed body, so a corrupt entry cannot be turned into a large allocation.
const MAX_DECOMPRESSED_BYTES: usize = 256 * 1024;

/// One reading, and where it came from.
#[derive(Debug, Clone)]
pub struct Reading {
    /// The same windows the endpoint path produces, from the same parser.
    pub windows: Vec<LimitWindow>,
    /// When the numbers were true, ms epoch: the response's own `Date:`, or the entry's modification
    /// time where that header is missing. Not "now" -- a cache entry is by nature already old, and
    /// how old is the whole question of whether it may be shown as live.
    pub captured_at: u64,
    /// The entry it was read from, for the log: which of the alternating keys answered is the first
    /// thing worth knowing when a reading looks wrong.
    pub entry: String,
}

/// The usage entries a scan found for one organization. Desktop rewrites these files in place when
/// it refreshes, so between full scans reading just these two or three answers as well as listing
/// the whole directory would. A new file (a new key) only a full scan can find.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct Watch {
    pub(crate) organization: String,
    pub(crate) entries: Vec<PathBuf>,
}

impl Watch {
    /// Whether the scan saw any usage entry of this account at all: Desktop is signed into it, even
    /// while nothing it holds is recent.
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

/// The newest reading among the entries a previous scan found, without listing the directory.
/// Entries that have gone since drop out of the returned watch; an empty one means a full scan.
pub fn read_watched(watch: &Watch, now: u64) -> (Option<Reading>, Watch) {
    let mut entries: Vec<(PathBuf, SystemTime)> = watch.entries.iter()
        .filter_map(|path| Some((path.clone(), std::fs::metadata(path).and_then(|m| m.modified()).ok()?)))
        .collect();
    entries.sort_by(|a, b| b.1.cmp(&a.1));
    let reading = newest_reading(&entries, &watch.organization, now);
    (reading, Watch { organization: watch.organization.clone(), entries: entries.into_iter().map(|(p, _)| p).collect() })
}

/// Where Claude Desktop keeps its HTTP cache. Every location that exists is scanned, because the
/// install flavour (MSIX, the classic installer, Linux) decides which one it is:
/// `%LOCALAPPDATA%\Claude-Data\<package>\Cache\Cache_Data` for the current Windows build,
/// `%APPDATA%\Claude\Cache\Cache_Data` (and `~/.config/Claude/...` on Linux) for the classic layout,
/// and the MSIX-virtualised copy of that under `%LOCALAPPDATA%\Packages\Claude_*`.
#[cfg(not(test))]
pub fn default_dirs() -> Vec<PathBuf> {
    let cache = |root: PathBuf| root.join("Cache").join("Cache_Data");
    let mut out = Vec::new();
    if let Some(config) = dirs::config_dir() {
        out.push(cache(config.join("Claude")));
    }
    if let Some(local) = dirs::data_local_dir() {
        for (parent, prefix, inner) in [("Claude-Data", "", None), ("Packages", "Claude_", Some(["LocalCache", "Roaming", "Claude"]))] {
            let Ok(entries) = std::fs::read_dir(local.join(parent)) else { continue };
            for e in entries.flatten() {
                if !e.file_name().to_string_lossy().starts_with(prefix) { continue; }
                let mut root = e.path();
                if let Some(parts) = inner { for p in parts { root = root.join(p); } }
                out.push(cache(root));
            }
        }
    }
    out.retain(|d| d.is_dir());
    out
}

/// Tests never read the developer's own Desktop cache: whichever reading it happens to hold would
/// decide whether they pass. They hand `read` their own directory instead.
#[cfg(test)]
pub fn default_dirs() -> Vec<PathBuf> {
    Vec::new()
}

/// The most recent usable reading, or None.
///
/// `organization` is not cosmetic. Claude Desktop is signed into exactly one account, while
/// Codenotch shows one account per Claude Code profile -- so handing Desktop's numbers to whichever
/// account asked first would put one account's session on another's card. The cache key carries
/// the organization's UUID and Claude Code records the same UUID per profile, so the two must match.
///
/// `None` is only for the default profile when Claude Code recorded no organization (its account
/// file was never written, or names none). It is accepted only while every usage entry examined
/// names one and the same organization: with two accounts in the cache there is no telling whose
/// numbers these would be, and showing nothing beats showing someone else's.
///
/// Always scans rather than remembering the last winning file. Desktop asks for both `.../usage`
/// and `.../usage?skip_spend=1` -- two keys, two files -- and alternates which one it refreshes, so
/// one file's own age says nothing about whether its sibling has since become the newer answer.
///
/// Freshness is deliberately not judged here. This returns the newest reading there is, with the
/// timestamp it actually has; whether that is recent enough to show as live is the caller's call.
/// Alongside it comes the `Watch` over this organization's usage entries, reading or not.
pub fn read(dirs: &[PathBuf], organization: Option<&str>, now: u64) -> (Option<Reading>, Watch) {
    let usage: Vec<(PathBuf, SystemTime, String)> = recent_entries(dirs).into_iter()
        .filter_map(|(path, at)| {
            let org = read_key(&path).as_deref().and_then(usage_organization)?.to_string();
            Some((path, at, org))
        })
        .collect();
    let target = match organization {
        Some(org) => org.to_string(),
        None => {
            let mut orgs = usage.iter().map(|(_, _, org)| org);
            let Some(first) = orgs.next() else { return (None, Watch::default()) };
            if orgs.any(|org| org != first) { return (None, Watch::default()); }
            first.clone()
        }
    };
    let mine: Vec<(PathBuf, SystemTime)> = usage.into_iter().filter(|(_, _, org)| *org == target).map(|(path, at, _)| (path, at)).collect();
    let reading = newest_reading(&mine, &target, now);
    (reading, Watch { organization: target, entries: mine.into_iter().map(|(path, _)| path).collect() })
}

/// The first entry of `entries` (newest first) that reads as this organization's usage.
fn newest_reading(entries: &[(PathBuf, SystemTime)], target: &str, now: u64) -> Option<Reading> {
    for (path, _) in entries {
        // The organization is checked twice on purpose: once against the key alone, to decide
        // whether the entry is worth reading whole, and once against the bytes actually parsed.
        // Chromium can rewrite the file between those two reads, and the one thing that must
        // never happen is another account's numbers reaching this card.
        let Some((bytes, modified)) = read_entry(path) else { continue };
        let Some(parsed) = parse(&bytes) else { continue };
        if parsed.organization != target { continue; }
        let Ok(body) = serde_json::from_slice::<serde_json::Value>(&parsed.body) else { continue };
        let windows = crate::usage::parse_response(&body);
        // A response that parses but names no window is not a reading: letting it through would
        // draw an empty card rather than falling through to a source that works.
        if windows.is_empty() { continue; }
        return Some(Reading {
            windows,
            captured_at: parsed.date.or(modified).unwrap_or(now),
            entry: path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
        });
    }
    None
}

/// For doctor: which cache directory was found and how old its newest usage entry is. Names no
/// organization and reads no body.
pub fn describe(dirs: &[PathBuf], now: u64) -> String {
    if dirs.is_empty() {
        return "desktop cache: not found (Claude Desktop not installed or never opened)".into();
    }
    let places = dirs.iter().map(|d| d.display().to_string()).collect::<Vec<_>>().join(", ");
    let newest = recent_entries(dirs).into_iter()
        .find(|(path, _)| read_key(path).as_deref().and_then(usage_organization).is_some())
        .and_then(|(_, modified)| ms(modified));
    match newest {
        Some(at) => format!("desktop cache: {places} · newest usage entry {}s ago", now.saturating_sub(at) / 1000),
        None => format!("desktop cache: {places} · no usage entry yet"),
    }
}

fn ms(t: SystemTime) -> Option<u64> {
    t.duration_since(UNIX_EPOCH).ok().map(|d| d.as_millis() as u64)
}

/// Candidate entry files, most recently modified first, capped. Dated and sized from the listing
/// itself, so the size cap costs no extra stat -- and entries that vanish between the listing and
/// here simply drop out, which happens constantly: Chromium evicts while we look.
fn recent_entries(dirs: &[PathBuf]) -> Vec<(PathBuf, SystemTime)> {
    let mut out = Vec::new();
    for dir in dirs {
        let Ok(entries) = std::fs::read_dir(dir) else { continue };
        for e in entries.flatten() {
            // `_0` is the stream file that holds the body. Chromium writes `_1` and `_s` beside it
            // for other streams, and the index lives in a subdirectory.
            if !e.file_name().to_string_lossy().ends_with("_0") { continue; }
            let Ok(meta) = e.metadata() else { continue };
            if !meta.is_file() || meta.len() <= HEADER_BYTES as u64 || meta.len() > MAX_ENTRY_BYTES { continue; }
            let Ok(modified) = meta.modified() else { continue };
            out.push((e.path(), modified));
        }
    }
    out.sort_by(|a, b| b.1.cmp(&a.1));
    out.truncate(MAX_ENTRIES_EXAMINED);
    out
}

/// Just the header and at most a key's worth after it. Every candidate is rejected on its URL
/// alone, so this app never reads the bodies of pages it has no business looking at.
///
/// Read, not memory-mapped: Chromium owns these files and rewrites and truncates them underneath
/// us. `std::fs::File` opens with read, write and delete sharing on Windows, so an entry Chromium
/// holds open is still readable; the worst case is a torn snapshot, which parses to None.
///
/// The header first and then exactly the key it announces, so a look costs a few hundred bytes
/// rather than the key cap: a scan makes thousands of these.
fn read_key(path: &Path) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let mut head = vec![0u8; HEADER_BYTES];
    file.read_exact(&mut head).ok()?;
    if u64::from_le_bytes(head[0..8].try_into().ok()?) != ENTRY_MAGIC { return None; }
    let key_length = u32::from_le_bytes(head[12..16].try_into().ok()?) as usize;
    if key_length == 0 || key_length > MAX_KEY_BYTES { return None; }
    file.take(key_length as u64).read_to_end(&mut head).ok()?;
    key_in(&head).map(String::from)
}

/// The entry's bytes and when they were last written, both from one open handle, bounded. The
/// timestamp comes off the same handle as the bytes so it cannot date bytes it never saw.
fn read_entry(path: &Path) -> Option<(Vec<u8>, Option<u64>)> {
    let file = std::fs::File::open(path).ok()?;
    let modified = file.metadata().ok().and_then(|m| m.modified().ok()).and_then(ms);
    let mut bytes = Vec::new();
    file.take(MAX_ENTRY_BYTES).read_to_end(&mut bytes).ok()?;
    Some((bytes, modified))
}

#[derive(Debug, PartialEq)]
struct Parsed {
    body: Vec<u8>,
    /// Whose usage this is, from the URL in the key.
    organization: String,
    /// From the response's `Date:` header, ms epoch, when it was found.
    date: Option<u64>,
}

/// Pulls the usage JSON, its organization and its `Date:` out of one entry.
fn parse(entry: &[u8]) -> Option<Parsed> {
    let key = key_in(entry)?;
    let organization = usage_organization(key)?.to_string();
    // `key_length` is a byte count, and the key decoded from exactly that many bytes, so this lands
    // where the key ended.
    let body_start = HEADER_BYTES + key.len();
    let frame = entry.get(body_start..)?;
    if frame.len() <= ZSTD_MAGIC.len() || frame[..ZSTD_MAGIC.len()] != ZSTD_MAGIC {
        // The shape most likely to change: Chromium negotiates the encoding and could be handed
        // gzip or brotli tomorrow. Nothing to do about it here but fall through.
        return None;
    }
    let (body, frame_size) = decompress(frame)?;
    // Everything after the frame is the stream Chromium wrote next, which is where the header
    // block lives. Bounding the search to it keeps `date:` from being found in the body's own JSON.
    let date = http_date(frame.get(frame_size..).unwrap_or(&[]));
    Some(Parsed { body, organization, date })
}

/// The cache key an entry begins with, or None when these bytes are not a Simple Cache entry. The
/// key length is a number out of the file, so it is bounded before it is believed.
fn key_in(entry: &[u8]) -> Option<&str> {
    if entry.len() <= HEADER_BYTES || u64::from_le_bytes(entry[0..8].try_into().ok()?) != ENTRY_MAGIC {
        return None;
    }
    let key_length = u32::from_le_bytes(entry[12..16].try_into().ok()?) as usize;
    if key_length == 0 || key_length > MAX_KEY_BYTES { return None; }
    std::str::from_utf8(entry.get(HEADER_BYTES..HEADER_BYTES + key_length)?).ok()
}

/// Which organization a cache key's usage URL names, or None when the key is not a usage request.
///
/// Keys carry a cache-partition prefix -- `1/0/_dk_https://claude.ai ...` -- so this matches the URL
/// inside rather than anchoring at the start. The host check is not decoration: without it this
/// would decompress the body of any site that happened to serve a path shaped like Anthropic's.
fn usage_organization(key: &str) -> Option<&str> {
    if !(key.contains("claude.ai") || key.contains("anthropic.com")) { return None; }
    const MARKER: &str = "/api/organizations/";
    let rest = &key[key.find(MARKER)? + MARKER.len()..];
    // Query and fragment are no part of the shape: the request has carried `?skip_spend=1` and
    // `?via=plan`, and could carry anything next.
    let path = rest.split(['?', '#']).next()?;
    // `<id>/usage`: one segment and then the endpoint, so `<id>/usage/something-else` is not it.
    let mut segments = path.split('/');
    let (id, endpoint) = (segments.next()?, segments.next()?);
    (!id.is_empty() && endpoint == "usage" && segments.next().is_none()).then_some(id)
}

/// The response's `Date:`, found in the header block Chromium stores after the body. That block is
/// a run of NUL-separated `name:value` strings, enough structure to read one field without parsing
/// the pickle around it. Names arrive lower-cased over HTTP/2 and HTTP/3 and in their original case
/// over HTTP/1.1, so both are tried.
fn http_date(trailer: &[u8]) -> Option<u64> {
    for name in [&b"\0date:"[..], &b"\0Date:"[..]] {
        let Some(start) = trailer.windows(name.len()).position(|w| w == name) else { continue };
        let value = &trailer[start + name.len()..];
        let end = value.iter().position(|&b| b == 0).unwrap_or(value.len());
        let Ok(text) = std::str::from_utf8(&value[..end]) else { continue };
        if let Ok(date) = chrono::DateTime::parse_from_rfc2822(text.trim()) {
            if let Ok(at) = u64::try_from(date.timestamp_millis()) { return Some(at); }
        }
    }
    None
}

/// The zstd frame at the start of `bytes`, decompressed, and how many bytes the frame took up --
/// `bytes` runs to the end of the entry, so it holds the frame and whatever Chromium wrote after it.
/// The decoder's own read position is authoritative about the boundary.
fn decompress(bytes: &[u8]) -> Option<(Vec<u8>, usize)> {
    use std::io::Cursor;
    let mut cursor = Cursor::new(bytes);
    let mut decoder = ruzstd::FrameDecoder::new();
    decoder.reset(&mut cursor).ok()?;
    fn collect(decoder: &mut ruzstd::FrameDecoder, out: &mut Vec<u8>) -> Option<()> {
        let available = decoder.can_collect();
        if available > 0 {
            let mut buf = vec![0u8; available];
            let n = decoder.read(&mut buf).ok()?;
            out.extend_from_slice(&buf[..n]);
        }
        // Corrupt, or bigger than any usage response: the same answer either way.
        (out.len() <= MAX_DECOMPRESSED_BYTES).then_some(())
    }
    let mut out: Vec<u8> = Vec::new();
    while !decoder.is_finished() {
        let before = cursor.position();
        // Truncated mid-frame is an error here, and so is every other way a frame can be bad.
        decoder.decode_blocks(&mut cursor, ruzstd::BlockDecodingStrategy::UptoBytes(64 * 1024)).ok()?;
        collect(&mut decoder, &mut out)?;
        if cursor.position() == before && !decoder.is_finished() && decoder.can_collect() == 0 {
            return None; // no progress: never spin on a frame that will not finish
        }
    }
    collect(&mut decoder, &mut out)?;
    if out.is_empty() { return None; }
    Some((out, cursor.position() as usize))
}

#[cfg(test)]
mod tests {
    use super::*;

    const ORG: &str = "11111111-2222-3333-4444-555555555555";
    const OTHER: &str = "99999999-8888-7777-6666-555555555555";
    const BODY: &str = r#"{"five_hour":{"utilization":42.0,"resets_at":"2099-01-01T05:00:00+00:00"},"seven_day":{"utilization":13.0,"resets_at":"2099-01-07T00:00:00+00:00"}}"#;

    /// A zstd frame holding `data` as one raw (stored) block: single segment, content size
    /// declared, no checksum. What a real encoder emits for incompressible input, and enough to
    /// drive the decoder without pulling an encoder into the tests.
    fn raw_zstd(data: &[u8]) -> Vec<u8> {
        let mut out = ZSTD_MAGIC.to_vec();
        if data.len() < 256 {
            out.push(0x20); // Single_Segment, 1-byte Frame_Content_Size
            out.push(data.len() as u8);
        } else {
            out.push(0x60); // Single_Segment, 2-byte Frame_Content_Size (stored minus 256)
            out.extend_from_slice(&((data.len() - 256) as u16).to_le_bytes());
        }
        let header = 1u32 | ((data.len() as u32) << 3); // Last_Block, Raw, Block_Size
        out.extend_from_slice(&header.to_le_bytes()[..3]);
        out.extend_from_slice(data);
        out
    }

    fn entry_with(key: &str, frame: &[u8], trailer: &[u8]) -> Vec<u8> {
        let mut out = ENTRY_MAGIC.to_le_bytes().to_vec();
        out.extend_from_slice(&5u32.to_le_bytes()); // version
        out.extend_from_slice(&(key.len() as u32).to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes()); // key hash
        out.extend_from_slice(&[0u8; 4]); // padding
        out.extend_from_slice(key.as_bytes());
        out.extend_from_slice(frame);
        out.extend_from_slice(trailer);
        out
    }

    fn key_for(org: &str, query: &str) -> String {
        format!("1/0/_dk_https://claude.ai https://claude.ai https://claude.ai/api/organizations/{org}/usage{query}")
    }

    fn usage_entry(org: &str, body: &str, date: Option<&str>) -> Vec<u8> {
        let trailer = match date {
            Some(d) => format!("\u{0}HTTP/1.1 200\u{0}content-encoding:zstd\u{0}date:{d}\u{0}\u{0}"),
            None => "\u{0}HTTP/1.1 200\u{0}\u{0}".to_string(),
        };
        entry_with(&key_for(org, "?skip_spend=1"), &raw_zstd(body.as_bytes()), trailer.as_bytes())
    }

    fn fixture_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("codenotch-desktop-cache-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// Written oldest first, each a little later than the one before, so "newest" is unambiguous
    /// whatever the filesystem's timestamp resolution.
    fn write_entries(dir: &Path, entries: &[(&str, Vec<u8>)]) {
        let start = SystemTime::now() - std::time::Duration::from_secs(600);
        for (index, (name, bytes)) in entries.iter().enumerate() {
            let path = dir.join(name);
            std::fs::write(&path, bytes).unwrap();
            let file = std::fs::File::options().write(true).open(&path).unwrap();
            file.set_modified(start + std::time::Duration::from_secs(index as u64 * 10)).unwrap();
        }
    }

    #[test]
    fn the_key_is_read_only_from_a_simple_cache_entry_with_a_believable_length() {
        let good = entry_with("https://claude.ai/x", &[], &[]);
        assert_eq!(key_in(&good), Some("https://claude.ai/x"));
        let mut wrong_magic = good.clone();
        wrong_magic[0] ^= 0xff;
        assert_eq!(key_in(&wrong_magic), None);
        let mut too_long = good.clone();
        too_long[12..16].copy_from_slice(&((MAX_KEY_BYTES + 1) as u32).to_le_bytes());
        assert_eq!(key_in(&too_long), None, "a length past the cap is not believed");
        let mut past_end = good.clone();
        past_end[12..16].copy_from_slice(&1000u32.to_le_bytes());
        assert_eq!(key_in(&past_end), None, "a length past the file's end is not believed");
        assert_eq!(key_in(&good[..HEADER_BYTES]), None);
    }

    #[test]
    fn only_a_claude_usage_url_names_an_organization() {
        assert_eq!(usage_organization(&key_for(ORG, "")), Some(ORG));
        assert_eq!(usage_organization(&key_for(ORG, "?skip_spend=1")), Some(ORG));
        assert_eq!(usage_organization(&key_for(ORG, "?via=plan#x")), Some(ORG));
        assert_eq!(usage_organization(&format!("https://evil.example/api/organizations/{ORG}/usage")), None);
        assert_eq!(usage_organization(&format!("https://claude.ai/api/organizations/{ORG}/usage/extra")), None);
        assert_eq!(usage_organization(&format!("https://claude.ai/api/organizations/{ORG}/members")), None);
        assert_eq!(usage_organization("https://claude.ai/api/organizations//usage"), None);
    }

    #[test]
    fn an_entry_parses_to_its_body_organization_and_date() {
        let parsed = parse(&usage_entry(ORG, BODY, Some("Sun, 06 Dec 2026 19:05:29 GMT"))).unwrap();
        assert_eq!(parsed.organization, ORG);
        assert_eq!(parsed.body, BODY.as_bytes());
        let expected = chrono::DateTime::parse_from_rfc2822("Sun, 06 Dec 2026 19:05:29 GMT").unwrap().timestamp_millis() as u64;
        assert_eq!(parsed.date, Some(expected));
    }

    #[test]
    fn a_body_of_several_hundred_bytes_decodes_too() {
        let long = format!(r#"{{"pad":"{}","five_hour":{{"utilization":1,"resets_at":"2099-01-01T00:00:00Z"}}}}"#, "x".repeat(400));
        assert_eq!(parse(&usage_entry(ORG, &long, None)).unwrap().body, long.as_bytes());
    }

    #[test]
    fn the_date_header_is_found_in_either_case_and_its_absence_is_not_an_error() {
        let upper = format!("\u{0}HTTP/1.1 200\u{0}Date:Mon, 07 Dec 2026 08:00:00 GMT\u{0}");
        assert!(http_date(upper.as_bytes()).is_some());
        assert_eq!(parse(&usage_entry(ORG, BODY, None)).unwrap().date, None);
        assert_eq!(http_date(b"\0date:not a date\0"), None);
    }

    #[test]
    fn a_body_that_is_not_a_whole_zstd_frame_is_no_reading() {
        let key = key_for(ORG, "");
        assert_eq!(parse(&entry_with(&key, BODY.as_bytes(), &[])), None, "not zstd");
        let frame = raw_zstd(BODY.as_bytes());
        assert_eq!(parse(&entry_with(&key, &frame[..frame.len() - 10], &[])), None, "truncated mid-frame");
    }

    #[test]
    fn the_newest_entry_of_the_asked_organization_wins_and_another_account_never_does() {
        let dir = fixture_dir("match");
        let older = BODY.replace("42.0", "30.0");
        let other = BODY.replace("42.0", "99.0");
        write_entries(&dir, &[
            ("a_0", usage_entry(ORG, &older, None)),
            ("b_0", usage_entry(ORG, BODY, None)),
            ("c_0", usage_entry(OTHER, &other, None)),
        ]);
        let dirs = vec![dir.clone()];
        let (reading, watch) = read(&dirs, Some(ORG), 0);
        let reading = reading.unwrap();
        assert_eq!(reading.entry, "b_0");
        assert_eq!(reading.windows.iter().find(|w| w.id == "session").unwrap().used, 0.42);
        assert!(reading.captured_at > 0, "an entry with no Date: is dated by its file");
        assert_eq!(watch.entries.len(), 2, "both of this account's entries are watched, the other account's not");
        let (none, unknown) = read(&dirs, Some("00000000-0000-0000-0000-000000000000"), 0);
        assert!(none.is_none() && unknown.is_empty());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn the_watched_entries_alone_give_the_newest_reading_without_a_scan() {
        let dir = fixture_dir("watch");
        let newer = BODY.replace("42.0", "50.0");
        write_entries(&dir, &[("a_0", usage_entry(ORG, BODY, None)), ("b_0", usage_entry(ORG, BODY, None))]);
        let (_, watch) = read(&[dir.clone()], Some(ORG), 0);
        // Desktop refreshes the older sibling in place, and a file no scan has seen appears beside it.
        std::fs::write(dir.join("a_0"), usage_entry(ORG, &newer, None)).unwrap();
        std::fs::write(dir.join("c_0"), usage_entry(ORG, BODY, None)).unwrap();
        let (reading, kept) = read_watched(&watch, 0);
        let reading = reading.unwrap();
        assert_eq!(reading.entry, "a_0", "the rewritten sibling is the newest now");
        assert_eq!(reading.windows.iter().find(|w| w.id == "session").unwrap().used, 0.5);
        assert_eq!(kept.entries.len(), 2, "a new file waits for a full scan");
        std::fs::remove_file(dir.join("a_0")).unwrap();
        std::fs::remove_file(dir.join("b_0")).unwrap();
        let (gone, emptied) = read_watched(&kept, 0);
        assert!(gone.is_none() && emptied.is_empty(), "entries that went drop out");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn with_no_recorded_organization_only_a_lone_one_is_trusted() {
        let lone = fixture_dir("lone");
        write_entries(&lone, &[("a_0", usage_entry(ORG, BODY, None))]);
        assert_eq!(read(&[lone.clone()], None, 0).0.map(|r| r.entry).as_deref(), Some("a_0"));
        let two = fixture_dir("two");
        write_entries(&two, &[("a_0", usage_entry(ORG, BODY, None)), ("b_0", usage_entry(OTHER, BODY, None))]);
        let (reading, watch) = read(&[two.clone()], None, 0);
        assert!(reading.is_none() && watch.is_empty(), "two accounts in the cache: whose would it be?");
        let _ = std::fs::remove_dir_all(lone);
        let _ = std::fs::remove_dir_all(two);
    }

    #[test]
    fn oversized_and_unrelated_entries_are_skipped_without_reading_them() {
        let dir = fixture_dir("skip");
        let mut huge = usage_entry(ORG, BODY, None);
        huge.resize(MAX_ENTRY_BYTES as usize + 1, 0);
        write_entries(&dir, &[
            ("a_0", usage_entry(ORG, BODY, None)),
            ("b_0", huge),
            ("c_1", usage_entry(ORG, BODY, None)),
            ("d_0", entry_with("https://claude.ai/api/bootstrap", &raw_zstd(b"{}"), &[])),
        ]);
        assert_eq!(read(&[dir.clone()], Some(ORG), 0).0.map(|r| r.entry).as_deref(), Some("a_0"));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_usage_response_that_names_no_window_is_no_reading() {
        let dir = fixture_dir("empty");
        write_entries(&dir, &[("a_0", usage_entry(ORG, "{}", None))]);
        assert!(read(&[dir.clone()], Some(ORG), 0).0.is_none());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn doctor_names_no_organization() {
        let dir = fixture_dir("doctor");
        write_entries(&dir, &[("a_0", usage_entry(ORG, BODY, None))]);
        let line = describe(&[dir.clone()], ms(SystemTime::now()).unwrap());
        assert!(line.contains("newest usage entry"), "{line}");
        assert!(!line.contains(ORG));
        assert!(describe(&[], 0).contains("not found"));
        let _ = std::fs::remove_dir_all(dir);
    }
}
