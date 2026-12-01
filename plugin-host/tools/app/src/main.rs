//! tmux2-app: what the phone runs over ssh. It holds one control mode
//! client on the local server and turns the plugin bridge into JSON lines
//! on stdio, so a client needs neither the frame format nor zstd.
//!
//! In, one object per line:
//!   {"id":1,"call":"agents/list","payload":{}}   a service call
//!   {"subscribe":"agents/changed"}               a topic
//!   {"unsubscribe":"agents/changed"}
//!   {"id":2,"follow":"/path/x.jsonl","tail":60}  a transcript, then its growth
//!   {"id":5,"page":"/path/x.jsonl","before":"<key>","count":100} earlier items
//!   {"unfollow":"/path/x.jsonl"}
//!   {"id":3,"session":"<claude session uuid>"}   its session file
//!   {"id":4,"image":"<base64 jpeg>"}             saved; the result is its path
//!   {"id":6,"fork":"<agent id>","pane":12,"session":"s","name"?:"n","prompt"?:"text"}
//!                                                a copy of it in a new window
//!   {"id":7,"keys":["2"],"pane":12}              pressed in that pane, as
//!                                                tmux names keys (Enter, Escape)
//! Out, one object per line:
//!   {"id":1,"result":<json or string>}           pages joined
//!   {"id":1,"error":"message"}
//!   {"event":"agents/changed","seq":3,"payload":<json or string>}
//!   {"id":2,"result":{"items":[...],"more":true,"oldest":"<key>"}} a tail or page
//!   {"transcript":"/path/x.jsonl","items":[...]} what it grew by
//!   {"closed":"why"}                             the server went away
//!
//! It never says hello. A hello makes this connection a link peer: it fires
//! link-up, and plugins start treating it as a server to hand work to. A
//! Call and a Subscribe need neither.

mod transcript;

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};

use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use tmux_bridge_codec::{decode, encode, Frame};

const FLAG_MORE: u32 = 1 << 0;
const FLAG_ERROR: u32 = 1 << 1;

enum Input {
    Line(String),
    Control(String),
    Closed(&'static str),
}

/// A bytes payload as the JSON the plugin meant, else as text.
fn value_of(payload: &[u8]) -> Value {
    serde_json::from_slice(payload)
        .unwrap_or_else(|_| Value::String(String::from_utf8_lossy(payload).into_owned()))
}

fn split_name(s: &str) -> Option<(String, String)> {
    let (plugin, rest) = s.split_once('/')?;
    Some((plugin.to_string(), rest.to_string()))
}

struct Bridge {
    stdin: std::process::ChildStdin,
}

impl Bridge {
    fn send(&mut self, frame: &Frame) -> std::io::Result<()> {
        let line = format!("plugin-bridge {}\n", STANDARD.encode(encode(frame)));
        self.stdin.write_all(line.as_bytes())?;
        self.stdin.flush()
    }
}

fn emit(out: &Arc<Mutex<std::io::Stdout>>, v: &Value) {
    let mut o = out.lock().unwrap();
    let _ = writeln!(o, "{v}");
    let _ = o.flush();
}

struct Session {
    next: u64,
    ids: HashMap<u64, Value>,
    follows: HashMap<String, Arc<AtomicBool>>,
    out: Arc<Mutex<std::io::Stdout>>,
}

/// A word for tmux's command parser and for the agents plugin's: both read
/// a single quote the way a shell does.
fn quoted(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''").replace('\n', " "))
}

/// `agents new` as a command on this server, not a bridge call: the plugin
/// refuses `new` from a link peer, whose words would name folders here, and
/// this is the owner's own ssh login. A control client has no pane, and
/// `new` needs one behind it, by id: it runs as the agent's own, where its
/// `@agents_new` goes unread. The new row in the list is the answer.
fn fork(v: &Value, bridge: &mut Bridge) -> Result<(), String> {
    let text = |key: &str| v.get(key).and_then(Value::as_str).filter(|s| !s.is_empty());
    let agent = text("fork").ok_or("fork: no agent")?;
    let session = text("session").ok_or("fork: no session")?;
    let pane = v.get("pane").and_then(Value::as_i64).ok_or("fork: no pane")?;
    let mut verb = format!("new --fork --resume {} --session {}", quoted(agent), quoted(session));
    if let Some(name) = text("name") {
        verb += &format!(" --name {}", quoted(name));
    }
    if let Some(prompt) = text("prompt") {
        let path = transcript::save_upload(prompt.as_bytes(), "txt").map_err(|e| e.to_string())?;
        verb += &format!(" --prompt-file {}", quoted(&path));
    }
    let line = format!("plugin-command -t %{pane} agents {}\n", quoted(&verb));
    bridge.stdin.write_all(line.as_bytes()).and_then(|()| bridge.stdin.flush()).map_err(|e| e.to_string())
}

/// Keys into an agent's pane, to answer a prompt the transcript cannot: a
/// permission question waits on the terminal, not in the file.
fn keys(v: &Value, bridge: &mut Bridge) -> Result<(), String> {
    let pane = v.get("pane").and_then(Value::as_i64).ok_or("keys: no pane")?;
    let keys: Vec<String> = v["keys"].as_array().ok_or("keys: none")?
        .iter().filter_map(Value::as_str).map(quoted).collect();
    if keys.is_empty() {
        return Err("keys: none".into());
    }
    let line = format!("send-keys -t %{pane} {}\n", keys.join(" "));
    bridge.stdin.write_all(line.as_bytes()).and_then(|()| bridge.stdin.flush()).map_err(|e| e.to_string())
}

fn request(line: &str, bridge: &mut Bridge, st: &mut Session) -> Result<(), String> {
    let v: Value = serde_json::from_str(line).map_err(|e| e.to_string())?;
    if v.get("fork").is_some() || v.get("keys").is_some() {
        let id = v.get("id").cloned().unwrap_or(Value::Null);
        let done = if v.get("fork").is_some() { fork(&v, bridge) } else { keys(&v, bridge) };
        emit(&st.out, &match done {
            Ok(()) => json!({ "id": id, "result": true }),
            Err(why) => json!({ "id": id, "error": why }),
        });
        return Ok(());
    }
    if let Some(path) = v.get("follow").and_then(Value::as_str) {
        let id = v.get("id").cloned().unwrap_or(Value::Null);
        let tail = v.get("tail").and_then(Value::as_u64).unwrap_or(300) as usize;
        let stop = Arc::new(AtomicBool::new(false));
        if let Some(old) = st.follows.insert(path.to_string(), Arc::clone(&stop)) {
            old.store(true, Ordering::Relaxed);
        }
        let (path, out) = (path.to_string(), Arc::clone(&st.out));
        std::thread::spawn(move || {
            transcript::follow(&path, tail, &stop, |items, first| match first {
                Some(mut page) => {
                    page["items"] = json!(items);
                    emit(&out, &json!({ "id": id, "result": page }));
                }
                None => emit(&out, &json!({ "transcript": path, "items": items })),
            });
        });
        return Ok(());
    }
    if let Some(path) = v.get("page").and_then(Value::as_str) {
        let id = v.get("id").cloned().unwrap_or(Value::Null);
        let before = v.get("before").and_then(Value::as_str).unwrap_or_default();
        let count = v.get("count").and_then(Value::as_u64).unwrap_or(100) as usize;
        emit(&st.out, &match transcript::page(path, before, count) {
            Ok(page) => json!({ "id": id, "result": page }),
            Err(why) => json!({ "id": id, "error": why.to_string() }),
        });
        return Ok(());
    }
    if let Some(session) = v.get("session").and_then(Value::as_str) {
        let id = v.get("id").cloned().unwrap_or(Value::Null);
        emit(&st.out, &json!({ "id": id, "result": transcript::session_file(session) }));
        return Ok(());
    }
    if let Some(data) = v.get("image").and_then(Value::as_str) {
        let id = v.get("id").cloned().unwrap_or(Value::Null);
        let saved = STANDARD
            .decode(data)
            .map_err(|e| e.to_string())
            .and_then(|bytes| transcript::save_upload(&bytes, "jpg").map_err(|e| e.to_string()));
        emit(&st.out, &match saved {
            Ok(path) => json!({ "id": id, "result": path }),
            Err(why) => json!({ "id": id, "error": why }),
        });
        return Ok(());
    }
    if let Some(path) = v.get("unfollow").and_then(Value::as_str) {
        if let Some(stop) = st.follows.remove(path) {
            stop.store(true, Ordering::Relaxed);
        }
        return Ok(());
    }
    if let Some(name) = v.get("call").and_then(Value::as_str) {
        let (plugin, method) = split_name(name).ok_or("call is plugin/method")?;
        let mut payload = v.get("payload").cloned().unwrap_or_else(|| json!({}));
        if let (Some("mailbox/deliver"), Some(body)) = (Some(name), payload["body"].as_str()) {
            payload["body"] = json!(format!("{}{body}", transcript::PHONE_NOTE));
        }
        let call_id = st.next;
        st.next += 1;
        st.ids.insert(call_id, v.get("id").cloned().unwrap_or(Value::Null));
        let payload = serde_json::to_vec(&payload).map_err(|e| e.to_string())?;
        bridge
            .send(&Frame::Call { call_id, plugin, method, payload })
            .map_err(|e| e.to_string())
    } else if let Some(name) = v.get("subscribe").and_then(Value::as_str) {
        let (plugin, topic) = split_name(name).ok_or("subscribe is plugin/topic")?;
        bridge.send(&Frame::Subscribe { plugin, topic }).map_err(|e| e.to_string())
    } else if let Some(name) = v.get("unsubscribe").and_then(Value::as_str) {
        let (plugin, topic) = split_name(name).ok_or("unsubscribe is plugin/topic")?;
        bridge.send(&Frame::Unsubscribe { plugin, topic }).map_err(|e| e.to_string())
    } else {
        Err("unknown request".into())
    }
}

fn main() {
    let mut args = std::env::args().skip(1);
    // `tmux2-app --items <file>`: a transcript's items as JSON, for the
    // comparison against the SDK's parser.
    if std::env::args().nth(1).as_deref() == Some("--items") {
        let path = std::env::args().nth(2).unwrap_or_default();
        println!("{}", Value::Array(transcript::load(&path).unwrap_or_default().0));
        return;
    }
    let tmux = args.next().unwrap_or_else(|| "tmux".into());
    let rest: Vec<String> = args.collect();
    let mut child = match Command::new(&tmux)
        .args(&rest)
        .args(["-C", "attach"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    {
        Ok(c) => c,
        Err(e) => {
            println!("{}", json!({ "closed": format!("{tmux}: {e}") }));
            return;
        }
    };
    let mut bridge = Bridge { stdin: child.stdin.take().unwrap() };
    let server = child.stdout.take().unwrap();
    let out = Arc::new(Mutex::new(std::io::stdout()));
    let (tx, rx) = mpsc::channel();

    let t = tx.clone();
    std::thread::spawn(move || {
        for line in std::io::stdin().lock().lines().map_while(Result::ok) {
            if t.send(Input::Line(line)).is_err() {
                return;
            }
        }
        let _ = t.send(Input::Closed("stdin closed"));
    });
    std::thread::spawn(move || {
        for line in BufReader::new(server).lines().map_while(Result::ok) {
            if tx.send(Input::Control(line)).is_err() {
                return;
            }
        }
        let _ = tx.send(Input::Closed("server closed"));
    });

    let _ = bridge.stdin.write_all(b"refresh-client -f no-output,ignore-size\n");
    let _ = bridge.stdin.flush();

    let mut st = Session { next: 1, ids: HashMap::new(), follows: HashMap::new(), out: Arc::clone(&out) };
    let mut pages: HashMap<u64, Vec<u8>> = HashMap::new();
    for input in rx {
        match input {
            Input::Line(line) => {
                if line.trim().is_empty() {
                    continue;
                }
                if let Err(e) = request(&line, &mut bridge, &mut st) {
                    emit(&out, &json!({ "error": e, "line": line }));
                }
            }
            Input::Control(line) => {
                let Some(b64) = line.strip_prefix("%bridge ") else { continue };
                let Some(frame) = STANDARD.decode(b64.trim()).ok().and_then(|b| decode(&b).ok()) else {
                    continue;
                };
                match frame {
                    Frame::Reply { call_id, flags, payload, .. } => {
                        let buf = pages.entry(call_id).or_default();
                        buf.extend_from_slice(&payload);
                        if flags & FLAG_ERROR == 0 && flags & FLAG_MORE != 0 {
                            continue;
                        }
                        let body = pages.remove(&call_id).unwrap_or_default();
                        let id = st.ids.remove(&call_id).unwrap_or(Value::Null);
                        if flags & FLAG_ERROR != 0 {
                            let msg = String::from_utf8_lossy(&body).into_owned();
                            emit(&out, &json!({ "id": id, "error": msg }));
                        } else {
                            emit(&out, &json!({ "id": id, "result": value_of(&body) }));
                        }
                    }
                    Frame::Event { plugin, topic, seq, payload } => {
                        let name = format!("{plugin}/{topic}");
                        emit(&out, &json!({ "event": name, "seq": seq, "payload": value_of(&payload) }));
                    }
                    Frame::Ping { nonce } => {
                        let _ = bridge.send(&Frame::Pong { nonce });
                    }
                    _ => {}
                }
            }
            Input::Closed(why) => {
                emit(&out, &json!({ "closed": why }));
                break;
            }
        }
    }
    let _ = child.kill();
    let _ = child.wait();
}
