//! A Claude Code transcript as the phone sees it. All knowledge of the
//! JSONL lives here, so a format change is a fix on the server and never
//! an app update.
//!
//! A record is one block of a message. The conversation is the chain of
//! `parentUuid` links ending at the last record: a rewind leaves lines in
//! the file that are not part of it. Subagent records are in the file only
//! as `isSidechain`, and a tool's result arrives in a later user record, so
//! an item is keyed and a later record may replace it.
//!
//! Item: {key, kind: user|assistant|reasoning|tool|notice, ts, text?,
//! name?, input?, output?, state?: running|done|error}.

use std::collections::{HashMap, HashSet};
use std::io::{Read, Seek, SeekFrom};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use serde_json::{json, Value};

/// How often a followed file is checked. A stat is cheap and the file only
/// grows a block at a time.
const POLL: Duration = Duration::from_millis(250);
/// A tool's output past this many characters is cut: a phone shows the
/// start of a build log, it does not want the megabytes.
const OUTPUT_MAX: usize = 16 * 1024;

#[derive(Default)]
struct Items {
    list: Vec<Value>,
    at: HashMap<String, usize>,
}

impl Items {
    fn put(&mut self, item: Value, changed: &mut Vec<Value>) {
        let key = item["key"].as_str().unwrap_or_default().to_string();
        changed.push(item.clone());
        match self.at.get(&key) {
            Some(&i) => self.list[i] = item,
            None => {
                self.at.insert(key, self.list.len());
                self.list.push(item);
            }
        }
    }
}

fn clip(s: &str) -> Value {
    if s.len() <= OUTPUT_MAX {
        return json!(s);
    }
    let mut end = OUTPUT_MAX;
    while !s.is_char_boundary(end) {
        end -= 1;
    }
    json!(format!("{}\n… cut, {} bytes in all", &s[..end], s.len()))
}

/// What a tool result's `content` says: a string, or text blocks.
fn result_text(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Array(a) => a
            .iter()
            .filter_map(|b| b.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

fn apply(rec: &Value, items: &mut Items, changed: &mut Vec<Value>) {
    if rec.get("isSidechain").and_then(Value::as_bool) == Some(true) {
        return;
    }
    let ts = rec.get("timestamp").cloned().unwrap_or(Value::Null);
    let uuid = rec.get("uuid").and_then(Value::as_str).unwrap_or_default();
    let kind = rec.get("type").and_then(Value::as_str).unwrap_or_default();
    if kind == "system" && rec.get("subtype").and_then(Value::as_str) == Some("compact_boundary") {
        let item = json!({ "key": uuid, "kind": "notice", "ts": ts, "text": "Conversation compacted" });
        items.put(item, changed);
        return;
    }
    // A message that arrives during a turn, typed or from the mailbox, is
    // not a user record: it joins the turn as an attachment.
    if kind == "attachment" && rec["attachment"]["type"].as_str() == Some("queued_command") {
        let att = &rec["attachment"];
        if let Some(text) = att["prompt"].as_str().filter(|t| !t.starts_with("<task-notification>")) {
            let key = att["source_uuid"].as_str().unwrap_or(uuid);
            items.put(json!({ "key": key, "kind": "user", "ts": ts, "text": text }), changed);
        }
        return;
    }
    if kind != "user" && kind != "assistant" {
        return;
    }
    // A meta record is machinery, except a message from another session:
    // that is how the phone's own messages land.
    let peer = rec["origin"]["kind"].as_str() == Some("peer");
    if rec.get("isMeta").and_then(Value::as_bool) == Some(true) && !peer {
        return;
    }
    let content = &rec["message"]["content"];
    if let Some(s) = content.as_str() {
        items.put(json!({ "key": uuid, "kind": kind, "ts": ts, "text": s }), changed);
        return;
    }
    let Some(blocks) = content.as_array() else { return };
    for (i, b) in blocks.iter().enumerate() {
        let key = format!("{uuid}:{i}");
        match b.get("type").and_then(Value::as_str).unwrap_or_default() {
            "text" => {
                let text = b.get("text").and_then(Value::as_str).unwrap_or_default();
                items.put(json!({ "key": key, "kind": kind, "ts": ts, "text": text }), changed);
            }
            "thinking" => {
                let text = b.get("thinking").and_then(Value::as_str).unwrap_or_default();
                if !text.is_empty() {
                    items.put(json!({ "key": key, "kind": "reasoning", "ts": ts, "text": text }), changed);
                }
            }
            "tool_use" => {
                let item = json!({
                    "key": b.get("id").cloned().unwrap_or(json!(key)),
                    "kind": "tool",
                    "ts": ts,
                    "name": b.get("name").cloned().unwrap_or(Value::Null),
                    "input": b.get("input").cloned().unwrap_or(Value::Null),
                    "state": "running",
                });
                items.put(item, changed);
            }
            "tool_result" => {
                let id = b.get("tool_use_id").and_then(Value::as_str).unwrap_or_default();
                let Some(&i) = items.at.get(id) else { continue };
                let mut item = items.list[i].clone();
                let failed = b.get("is_error").and_then(Value::as_bool) == Some(true);
                item["state"] = json!(if failed { "error" } else { "done" });
                item["output"] = clip(&result_text(b.get("content").unwrap_or(&Value::Null)));
                items.put(item, changed);
            }
            _ => {}
        }
    }
}

/// The uuids of the conversation: the parent chain from the last record.
fn chain(recs: &[Value]) -> HashSet<String> {
    let parents: HashMap<&str, Option<&str>> = recs
        .iter()
        .filter_map(|r| {
            let uuid = r.get("uuid")?.as_str()?;
            let parent = r
                .get("parentUuid")
                .and_then(Value::as_str)
                .or_else(|| r.get("logicalParentUuid").and_then(Value::as_str));
            Some((uuid, parent))
        })
        .collect();
    let mut seen = HashSet::new();
    // The last record of any kind: a turn ends in attachments and system
    // records, and the message before them can sit on an older branch.
    let leaf = recs.iter().rev().find(|r| {
        r.get("uuid").is_some() && r.get("isSidechain").and_then(Value::as_bool) != Some(true)
    });
    let mut at = leaf.and_then(|r| r.get("uuid")?.as_str());
    while let Some(id) = at {
        if !seen.insert(id.to_string()) {
            break;
        }
        at = parents.get(id).copied().flatten();
    }
    seen
}

fn state_of(text: &str) -> (Items, u64) {
    let complete = text.rfind('\n').map_or(0, |i| i + 1);
    let recs: Vec<Value> =
        text[..complete].lines().filter_map(|l| serde_json::from_str(l).ok()).collect();
    let keep = chain(&recs);
    // The chain runs through one block of a message: parallel tool calls
    // hang off each other, so a message's other blocks and their results
    // are beside it. A result of a call not kept finds no item and is lost.
    let message_id = |r: &Value| r["message"]["id"].as_str().map(str::to_string);
    let kept_messages: HashSet<String> = recs
        .iter()
        .filter(|r| keep.contains(r["uuid"].as_str().unwrap_or_default()))
        .filter_map(message_id)
        .collect();
    let mut items = Items::default();
    let mut sink = Vec::new();
    for r in &recs {
        let in_chain = keep.contains(r["uuid"].as_str().unwrap_or_default());
        let in_message = message_id(r).is_some_and(|m| kept_messages.contains(&m));
        let is_result = r["message"]["content"]
            .as_array()
            .is_some_and(|c| c.iter().any(|b| b["type"].as_str() == Some("tool_result")));
        if in_chain || in_message || is_result {
            apply(r, &mut items, &mut sink);
        }
    }
    (items, complete as u64)
}

/// A live Claude session's `~/.claude/sessions/<pid>.json`, which names
/// its Remote Control session.
pub fn session_file(session: &str) -> Value {
    let dir = std::path::Path::new(&std::env::var("HOME").unwrap_or_default()).join(".claude/sessions");
    std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|e| e.path().extension().is_some_and(|x| x == "json"))
        .filter_map(|e| serde_json::from_slice::<Value>(&std::fs::read(e.path()).ok()?).ok())
        .find(|v| v["sessionId"].as_str() == Some(session))
        .unwrap_or(Value::Null)
}

/// Every item of a transcript, and how many bytes of it are complete lines.
pub fn load(path: &str) -> std::io::Result<(Vec<Value>, u64)> {
    let text = String::from_utf8_lossy(&std::fs::read(path)?).into_owned();
    let (items, done) = state_of(&text);
    Ok((items.list, done))
}

/// Hand `path`'s last `tail` items to `sink`, then every item that appears
/// or changes, until `stop`. The first call says whether earlier items
/// exist; a file that cannot be read is an empty first call.
pub fn follow(path: &str, tail: usize, stop: &AtomicBool, mut sink: impl FnMut(bool, Vec<Value>, bool)) {
    let text = std::fs::read(path).map(|b| String::from_utf8_lossy(&b).into_owned()).unwrap_or_default();
    let (mut items, mut done) = state_of(&text);
    drop(text);
    let from = items.list.len().saturating_sub(tail);
    sink(true, items.list[from..].to_vec(), from > 0);
    while !stop.load(Ordering::Relaxed) {
        std::thread::sleep(POLL);
        let Ok(mut file) = std::fs::File::open(path) else { continue };
        let Ok(len) = file.metadata().map(|m| m.len()) else { continue };
        if len <= done || file.seek(SeekFrom::Start(done)).is_err() {
            continue;
        }
        let mut bytes = Vec::new();
        if file.read_to_end(&mut bytes).is_err() {
            continue;
        }
        let Some(end) = bytes.iter().rposition(|b| *b == b'\n') else { continue };
        done += end as u64 + 1;
        let mut changed = Vec::new();
        for line in String::from_utf8_lossy(&bytes[..end]).lines() {
            if let Ok(rec) = serde_json::from_str::<Value>(line) {
                apply(&rec, &mut items, &mut changed);
            }
        }
        if !changed.is_empty() {
            sink(false, changed, false);
        }
    }
}
