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
//! Item: {key, kind: user|assistant|reasoning|tool|task|notice, ts, text?,
//! name?, input?, output?, state?: running|done|error|stopped, background?,
//! task?}.
//!
//! A subagent or shell sent to the background answers its call at once with
//! a handle in `toolUseResult`, and stays `running` until something ends it.
//! That is a `<task-notification>`, in any of the record forms it takes and
//! on or off the chain; a TaskStop; or the session exiting, which leaves no
//! record at all: `stopped` is then the state, from `sweep`.

use std::collections::{HashMap, HashSet};
use std::io::{Read, Seek, SeekFrom};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use serde_json::{json, Value};

/// How often a followed file is checked. A stat is cheap and the file only
/// grows a block at a time.
const POLL: Duration = Duration::from_millis(250);
/// Polls between checks that a followed session is still alive.
const SWEEP_POLLS: u32 = 20;
/// A tool's output past this many characters is cut: a phone shows the
/// start of a build log, it does not want the megabytes.
const OUTPUT_MAX: usize = 16 * 1024;

#[derive(Default)]
struct Items {
    list: Vec<Value>,
    at: HashMap<String, usize>,
    /// A background task's handle, to the key of the call that started it.
    tasks: HashMap<String, String>,
    /// Handles and call ids known to be over: a resumed session can write
    /// the notification ahead of the call.
    ended: HashSet<String>,
}

impl Items {
    fn finish(&mut self, id: &str, state: &str, changed: &mut Vec<Value>) {
        self.ended.insert(id.to_string());
        let key = self.tasks.get(id).map_or(id, String::as_str);
        let Some(&i) = self.at.get(key) else { return };
        if self.list[i]["state"].as_str() == Some("running") {
            let mut item = self.list[i].clone();
            item["state"] = json!(state);
            self.put(item, changed);
        }
    }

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

/// The text between `<tag>` and `</tag>`.
fn tag<'a>(text: &'a str, tag: &str) -> Option<&'a str> {
    let open = format!("<{tag}>");
    let start = text.find(&open)? + open.len();
    let len = text[start..].find(&format!("</{tag}>"))?;
    Some(&text[start..start + len])
}

/// Every `<tag>` value in `text`.
fn tags<'a>(text: &'a str, name: &'a str) -> impl Iterator<Item = &'a str> {
    let mut rest = text;
    std::iter::from_fn(move || {
        let value = tag(rest, name)?;
        let end = value.as_ptr() as usize - rest.as_ptr() as usize + value.len();
        rest = &rest[end..];
        Some(value)
    })
}

/// Close the tasks a notification reports over. A status that is not an
/// end, and a Monitor event with none, closes nothing.
fn report(rec: &Value, items: &mut Items, changed: &mut Vec<Value>) {
    let message = &rec["message"]["content"];
    let blocks = message.as_array().into_iter().flatten().filter_map(|b| b["text"].as_str());
    let texts = [rec["content"].as_str(), rec["attachment"]["prompt"].as_str(), message.as_str()];
    for text in texts.into_iter().flatten().chain(blocks) {
        if !text.contains("<task-notification>") {
            continue;
        }
        let state = match tag(text, "status") {
            Some("completed") => "done",
            Some("failed") => "error",
            Some("stopped" | "killed") => "stopped",
            _ => continue,
        };
        for id in tags(text, "tool-use-id").chain(tags(text, "task-id")) {
            items.finish(id, state, changed);
        }
    }
}

/// Goes ahead of a message from the phone. The mailbox's header gives the
/// agent a reply command, and it would use it, but the phone reads the
/// transcript: a mailbox reply lands nowhere anyone looks.
pub const PHONE_NOTE: &str = "[Sent from the tmux2 phone app, which shows this session's transcript. \
                              Answer in your normal response; do not send a mailbox message back.]\n";

/// What was typed on the phone, without the lines that carry it to the
/// agent: Claude's peer notice around it, the mailbox's reply header and
/// our note.
fn typed(text: &str) -> &str {
    let Some(rest) = text.strip_prefix("Another Claude session sent a message:\nMessage from iphone@") else {
        return text;
    };
    let Some(start) = rest.find(":\n") else { return text };
    let body = &rest[start + 2..];
    let body = body.strip_prefix(PHONE_NOTE).unwrap_or(body);
    body.split("\n\nThis came from another Claude session").next().unwrap_or(body)
}

/// A finished background task reporting in, as a card and not a message:
/// its summary, and its result behind it.
fn task_note(key: &str, ts: &Value, text: &str) -> Option<Value> {
    let note = text.strip_prefix("<task-notification>")?;
    let done = tag(note, "status") == Some("completed");
    Some(json!({
        "key": key,
        "kind": "task",
        "ts": ts,
        "text": tag(note, "summary").unwrap_or("Task finished"),
        "output": clip(tag(note, "result").unwrap_or_default()),
        "state": if done { "done" } else { "error" },
    }))
}

/// A tool call still going in the background, or a subagent in the
/// foreground: what a session is waiting on besides itself.
fn is_task(item: &Value) -> bool {
    item["state"].as_str() == Some("running")
        && (item["background"].as_bool() == Some(true)
            || matches!(item["name"].as_str(), Some("Agent" | "Task")))
}

fn apply(rec: &Value, items: &mut Items, changed: &mut Vec<Value>) {
    report(rec, items, changed);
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
        if let Some(text) = att["prompt"].as_str() {
            let key = att["source_uuid"].as_str().unwrap_or(uuid);
            let item = task_note(key, &ts, text);
            items.put(item.unwrap_or_else(|| json!({ "key": key, "kind": "user", "ts": ts, "text": typed(text) })), changed);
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
        let item = task_note(uuid, &ts, s);
        items.put(item.unwrap_or_else(|| json!({ "key": uuid, "kind": kind, "ts": ts, "text": typed(s) })), changed);
        return;
    }
    let Some(blocks) = content.as_array() else { return };
    // Which model answered, for the phone's title. Claude Code writes
    // "<synthetic>" on the replies it makes up itself.
    let model = rec["message"]["model"].as_str().filter(|m| !m.starts_with('<'));
    for (i, b) in blocks.iter().enumerate() {
        let key = format!("{uuid}:{i}");
        match b.get("type").and_then(Value::as_str).unwrap_or_default() {
            "text" => {
                let text = b.get("text").and_then(Value::as_str).unwrap_or_default();
                let item = task_note(&key, &ts, text);
                let mut item = item.unwrap_or_else(|| json!({ "key": key, "kind": kind, "ts": ts, "text": typed(text) }));
                if let Some(model) = model {
                    item["model"] = json!(model);
                }
                items.put(item, changed);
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
                    "model": model,
                });
                items.put(item, changed);
            }
            "tool_result" => {
                let id = b.get("tool_use_id").and_then(Value::as_str).unwrap_or_default();
                let Some(&i) = items.at.get(id) else { continue };
                let mut item = items.list[i].clone();
                let failed = b.get("is_error").and_then(Value::as_bool) == Some(true);
                let outcome = &rec["toolUseResult"];
                let task = match outcome["status"].as_str() {
                    Some("async_launched") => outcome["agentId"].as_str(),
                    _ => outcome["backgroundTaskId"].as_str(),
                };
                if let Some(task) = task {
                    item["background"] = json!(true);
                    item["task"] = json!(task);
                    items.tasks.insert(task.to_string(), id.to_string());
                }
                if failed || !task.is_some_and(|t| !items.ended.contains(t) && !items.ended.contains(id)) {
                    item["state"] = json!(if failed { "error" } else { "done" });
                }
                item["output"] = clip(&result_text(b.get("content").unwrap_or(&Value::Null)));
                let stops = (!failed && item["name"].as_str() == Some("TaskStop"))
                    .then(|| item["input"]["task_id"].as_str().map(str::to_string))
                    .flatten();
                items.put(item, changed);
                if let Some(task) = stops {
                    items.finish(&task, "stopped", changed);
                }
            }
            _ => {}
        }
    }
}

/// Is this transcript's session running now? Its pid file outlives a crash,
/// so the process has to answer too.
fn session_alive(session: &str) -> bool {
    let Some(pid) = session_file(session)["pid"].as_i64() else { return false };
    std::process::Command::new("kill")
        .args(["-0", &pid.to_string()])
        .stderr(std::process::Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

/// Close what no record will: every task of a session that has exited, and
/// a subagent the user stopped, which only its `.meta.json` says.
fn sweep(path: &str, items: &mut Items, changed: &mut Vec<Value>) {
    let running: Vec<Value> = items.list.iter().filter(|i| is_task(i)).cloned().collect();
    if running.is_empty() {
        return;
    }
    let file = std::path::Path::new(path);
    let session = file.file_stem().and_then(|s| s.to_str()).unwrap_or_default();
    let alive = session_alive(session);
    for mut item in running {
        let meta = file
            .with_extension("")
            .join(format!("subagents/agent-{}.meta.json", item["task"].as_str().unwrap_or_default()));
        let stopped = std::fs::read(meta)
            .ok()
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .is_some_and(|m| m["stoppedByUser"].as_bool() == Some(true));
        if !alive || stopped {
            item["state"] = json!("stopped");
            items.put(item, changed);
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

fn state_of(text: &str, path: &str) -> (Items, u64) {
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
        } else {
            report(r, &mut items, &mut sink);
        }
    }
    sweep(path, &mut items, &mut sink);
    (items, complete as u64)
}

/// Keep something from the phone where the agents on this host can read
/// it, under a name nobody else can reach. The OS clears the temp dir.
pub fn save_upload(bytes: &[u8], ext: &str) -> std::io::Result<String> {
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
    let dir = std::env::temp_dir().join("tmux2-phone");
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&dir)?;
    let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default();
    let path = dir.join(format!("{}.{ext}", stamp.as_nanos()));
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path)?;
    std::io::Write::write_all(&mut file, bytes)?;
    Ok(path.to_string_lossy().into_owned())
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
    let (items, done) = state_of(&text, path);
    Ok((items.list, done))
}

/// Where a run of items starts: what is before it, and its first key.
fn cursor(items: &[Value], from: usize) -> Value {
    json!({ "more": from > 0, "oldest": items.get(from).map_or(&Value::Null, |i| &i["key"]) })
}

/// The `count` items before `before`, for a phone scrolling up, with their
/// cursor. Keys outlive a tail, so an append cannot shift a page.
pub fn page(path: &str, before: &str, count: usize) -> std::io::Result<Value> {
    let (list, _) = load(path)?;
    let end = list.iter().position(|i| i["key"].as_str() == Some(before)).unwrap_or(0);
    let from = end.saturating_sub(count);
    let mut out = cursor(&list, from);
    out["items"] = json!(list[from..end]);
    Ok(out)
}

/// Hand `path`'s last `tail` items to `sink` with their cursor, then every
/// item that appears or changes, until `stop`. A file that cannot be read
/// is an empty first call.
pub fn follow(path: &str, tail: usize, stop: &AtomicBool, mut sink: impl FnMut(Vec<Value>, Option<Value>)) {
    let text = std::fs::read(path).map(|b| String::from_utf8_lossy(&b).into_owned()).unwrap_or_default();
    let (mut items, mut done) = state_of(&text, path);
    drop(text);
    let from = items.list.len().saturating_sub(tail);
    // A task started before the tail is still running now.
    let tasks = items.list[..from].iter().filter(|i| is_task(i)).cloned();
    sink(tasks.chain(items.list[from..].iter().cloned()).collect(), Some(cursor(&items.list, from)));
    let mut polls = 0u32;
    while !stop.load(Ordering::Relaxed) {
        std::thread::sleep(POLL);
        polls += 1;
        if polls % SWEEP_POLLS == 0 {
            let mut changed = Vec::new();
            sweep(path, &mut items, &mut changed);
            if !changed.is_empty() {
                sink(changed, None);
            }
        }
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
            sink(changed, None);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn typed_keeps_only_what_the_phone_sent() {
        let header = "Another Claude session sent a message:\nMessage from iphone@peer-1 via the tmux2 mailbox (reply: x):\n";
        let tail = "\n\nThis came from another Claude session - not typed by your user.";
        assert_eq!(typed(&format!("{header}{PHONE_NOTE}hello{tail}")), "hello");
        assert_eq!(typed(&format!("{header}older{tail}")), "older");
        assert_eq!(typed("plain"), "plain");
    }
}
