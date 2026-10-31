//! The bridge wire format: frames between two plugin hosts, or between a
//! host and anything else that speaks them (the phone's adapter), so it
//! carries no host state.
//!
//! Frame := magic "PGB1", u8 kind, u8 flags (bit 0: body is zstd), u32
//! raw body length, body. The body is a field block with inline (named)
//! keys, because interned ids differ between servers.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};
use tmux_plugin_abi::{FieldReader, FieldWriter, KeyRef, Role, ValueRef};

pub const MAGIC: &[u8; 4] = b"PGB1";
pub const FLAG_ZSTD: u8 = 1;
/// Bodies above this many bytes are compressed (level 3). Base64 on the
/// wire costs a third; compression pays it back on anything that matters.
pub const COMPRESS_ABOVE: usize = 4096;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Kind {
    Hello = 1,
    Push = 2,
    Call = 3,
    Reply = 4,
    Cancel = 5,
    Subscribe = 6,
    Unsubscribe = 7,
    Event = 8,
    Ping = 9,
    Pong = 10,
    Want = 11,
}

impl Kind {
    fn from_u8(v: u8) -> Option<Kind> {
        Some(match v {
            1 => Kind::Hello,
            2 => Kind::Push,
            3 => Kind::Call,
            4 => Kind::Reply,
            5 => Kind::Cancel,
            6 => Kind::Subscribe,
            7 => Kind::Unsubscribe,
            8 => Kind::Event,
            9 => Kind::Ping,
            10 => Kind::Pong,
            11 => Kind::Want,
            _ => return None,
        })
    }
}

/// One provider a host announces in `hello`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct HelloPlugin {
    pub name: String,
    pub role: Role,
    #[serde(default)]
    pub service_version: u32,
    /// The plugin's service version as `major.minor.patch`; "" for a
    /// plugin without the export, which every side accepts.
    #[serde(default)]
    pub version: String,
    /// blake3 of the module, hex; "" from a revision-0 peer.
    #[serde(default)]
    pub hash: String,
    #[serde(default)]
    pub size: u64,
    /// Where the peer can fetch the same module itself (a registry or
    /// url manifest entry on the sender), and its sidecar.
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub sidecar_url: Option<String>,
    /// serde_json of the LoadDescriptor a push would carry (role forced
    /// to Provider). Only for plugins the sender would push: its own,
    /// not ones pushed to it.
    #[serde(default)]
    pub descriptor: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Frame {
    Hello {
        abi: i32,
        host: String,
        plugins: Vec<HelloPlugin>,
        /// Capability names the sender grants pushed plugins.
        cap_ceiling: Vec<String>,
        /// Bridge protocol revision ([`BRIDGE_REV`]); 0 = an old peer.
        bridge: u32,
    },
    Push {
        /// serde_json of the LoadDescriptor (role forced to Provider,
        /// path and caps left for the receiver).
        descriptor: String,
        sidecar: Option<String>,
        /// blake3 of `wasm`, hex.
        hash: String,
        wasm: Vec<u8>,
    },
    Call { call_id: u64, plugin: String, method: String, payload: Vec<u8> },
    Reply { call_id: u64, page: u32, flags: u32, payload: Vec<u8> },
    Cancel { call_id: u64 },
    Subscribe { plugin: String, topic: String },
    Unsubscribe { plugin: String, topic: String },
    Event { plugin: String, topic: String, seq: u64, payload: Vec<u8> },
    Ping { nonce: u64 },
    Pong { nonce: u64 },
    /// The receiver of a hello asks for one listed plugin's bytes.
    Want { name: String, hash: String },
}

// ---------------------------------------------------------------------------
// Codec.
// ---------------------------------------------------------------------------

fn body_of(frame: &Frame) -> (Kind, Vec<u8>) {
    let mut w = FieldWriter::new();
    let kind = match frame {
        Frame::Hello { abi, host, plugins, cap_ceiling, bridge } => {
            w.i64(KeyRef::Name("abi"), i64::from(*abi));
            w.i64(KeyRef::Name("bridge"), i64::from(*bridge));
            w.str(KeyRef::Name("host"), host);
            w.json(
                KeyRef::Name("plugins"),
                &serde_json::to_string(plugins).unwrap_or_else(|_| "[]".into()),
            );
            w.json(
                KeyRef::Name("caps"),
                &serde_json::to_string(cap_ceiling).unwrap_or_else(|_| "[]".into()),
            );
            Kind::Hello
        }
        Frame::Push { descriptor, sidecar, hash, wasm } => {
            w.str(KeyRef::Name("descriptor"), descriptor);
            if let Some(s) = sidecar {
                w.str(KeyRef::Name("sidecar"), s);
            }
            w.str(KeyRef::Name("hash"), hash);
            w.bytes(KeyRef::Name("wasm"), wasm);
            Kind::Push
        }
        Frame::Call { call_id, plugin, method, payload } => {
            w.i64(KeyRef::Name("call"), *call_id as i64);
            w.str(KeyRef::Name("plugin"), plugin);
            w.str(KeyRef::Name("method"), method);
            w.bytes(KeyRef::Name("payload"), payload);
            Kind::Call
        }
        Frame::Reply { call_id, page, flags, payload } => {
            w.i64(KeyRef::Name("call"), *call_id as i64);
            w.i64(KeyRef::Name("page"), i64::from(*page));
            w.i64(KeyRef::Name("flags"), i64::from(*flags));
            w.bytes(KeyRef::Name("payload"), payload);
            Kind::Reply
        }
        Frame::Cancel { call_id } => {
            w.i64(KeyRef::Name("call"), *call_id as i64);
            Kind::Cancel
        }
        Frame::Subscribe { plugin, topic } => {
            w.str(KeyRef::Name("plugin"), plugin);
            w.str(KeyRef::Name("topic"), topic);
            Kind::Subscribe
        }
        Frame::Unsubscribe { plugin, topic } => {
            w.str(KeyRef::Name("plugin"), plugin);
            w.str(KeyRef::Name("topic"), topic);
            Kind::Unsubscribe
        }
        Frame::Event { plugin, topic, seq, payload } => {
            w.str(KeyRef::Name("plugin"), plugin);
            w.str(KeyRef::Name("topic"), topic);
            w.i64(KeyRef::Name("seq"), *seq as i64);
            w.bytes(KeyRef::Name("payload"), payload);
            Kind::Event
        }
        Frame::Ping { nonce } => {
            w.i64(KeyRef::Name("nonce"), *nonce as i64);
            Kind::Ping
        }
        Frame::Pong { nonce } => {
            w.i64(KeyRef::Name("nonce"), *nonce as i64);
            Kind::Pong
        }
        Frame::Want { name, hash } => {
            w.str(KeyRef::Name("plugin"), name);
            w.str(KeyRef::Name("hash"), hash);
            Kind::Want
        }
    };
    (kind, w.finish())
}

/// Encode a frame: magic, kind, flags, raw length, body (zstd above the
/// threshold).
pub fn encode(frame: &Frame) -> Vec<u8> {
    let (kind, body) = body_of(frame);
    let mut out = Vec::with_capacity(10 + body.len());
    out.extend_from_slice(MAGIC);
    out.push(kind as u8);
    let compressed = if body.len() > COMPRESS_ABOVE {
        zstd::bulk::compress(&body, 3).ok()
    } else {
        None
    };
    match compressed {
        Some(c) if c.len() < body.len() => {
            out.push(FLAG_ZSTD);
            out.extend_from_slice(&(body.len() as u32).to_le_bytes());
            out.extend_from_slice(&c);
        }
        _ => {
            out.push(0);
            out.extend_from_slice(&(body.len() as u32).to_le_bytes());
            out.extend_from_slice(&body);
        }
    }
    out
}

struct Fields {
    map: HashMap<String, Vec<u8>>,
    ints: HashMap<String, i64>,
    strs: HashMap<String, String>,
}

impl Fields {
    fn parse(body: &[u8]) -> Result<Self, String> {
        let mut f = Fields {
            map: HashMap::new(),
            ints: HashMap::new(),
            strs: HashMap::new(),
        };
        let reader = FieldReader::new(body).map_err(|e| e.to_string())?;
        for field in reader {
            let (key, value) = field.map_err(|e| e.to_string())?;
            let KeyRef::Name(name) = key else { continue };
            match value {
                ValueRef::I64(v) => {
                    f.ints.insert(name.to_string(), v);
                }
                ValueRef::Str(s) | ValueRef::Json(s) => {
                    f.strs.insert(name.to_string(), s.to_string());
                }
                ValueRef::Bytes(b) => {
                    f.map.insert(name.to_string(), b.to_vec());
                }
                _ => {}
            }
        }
        Ok(f)
    }

    fn int(&self, k: &str) -> Result<i64, String> {
        self.ints.get(k).copied().ok_or_else(|| format!("missing {k}"))
    }

    fn str(&self, k: &str) -> Result<String, String> {
        self.strs.get(k).cloned().ok_or_else(|| format!("missing {k}"))
    }

    fn bytes(&self, k: &str) -> Vec<u8> {
        self.map.get(k).cloned().unwrap_or_default()
    }
}

/// Decode a frame.
pub fn decode(bytes: &[u8]) -> Result<Frame, String> {
    if bytes.len() < 10 || &bytes[0..4] != MAGIC {
        return Err("not a bridge frame".into());
    }
    let kind = Kind::from_u8(bytes[4]).ok_or_else(|| format!("bad kind {}", bytes[4]))?;
    let flags = bytes[5];
    let raw_len = u32::from_le_bytes(bytes[6..10].try_into().unwrap()) as usize;
    if raw_len > 64 * 1024 * 1024 {
        return Err("frame too large".into());
    }
    let body: Vec<u8> = if flags & FLAG_ZSTD != 0 {
        zstd::bulk::decompress(&bytes[10..], raw_len).map_err(|e| e.to_string())?
    } else {
        bytes[10..].to_vec()
    };
    if body.len() != raw_len {
        return Err("frame length mismatch".into());
    }
    let f = Fields::parse(&body)?;
    Ok(match kind {
        Kind::Hello => Frame::Hello {
            abi: f.int("abi")? as i32,
            bridge: f.int("bridge").unwrap_or(0) as u32,
            host: f.str("host")?,
            plugins: serde_json::from_str(&f.str("plugins").unwrap_or_else(|_| "[]".into()))
                .unwrap_or_default(),
            cap_ceiling: serde_json::from_str(&f.str("caps").unwrap_or_else(|_| "[]".into()))
                .unwrap_or_default(),
        },
        Kind::Push => Frame::Push {
            descriptor: f.str("descriptor")?,
            sidecar: f.str("sidecar").ok(),
            hash: f.str("hash")?,
            wasm: f.bytes("wasm"),
        },
        Kind::Call => Frame::Call {
            call_id: f.int("call")? as u64,
            plugin: f.str("plugin")?,
            method: f.str("method")?,
            payload: f.bytes("payload"),
        },
        Kind::Reply => Frame::Reply {
            call_id: f.int("call")? as u64,
            page: f.int("page")? as u32,
            flags: f.int("flags")? as u32,
            payload: f.bytes("payload"),
        },
        Kind::Cancel => Frame::Cancel { call_id: f.int("call")? as u64 },
        Kind::Subscribe => Frame::Subscribe {
            plugin: f.str("plugin")?,
            topic: f.str("topic")?,
        },
        Kind::Unsubscribe => Frame::Unsubscribe {
            plugin: f.str("plugin")?,
            topic: f.str("topic")?,
        },
        Kind::Event => Frame::Event {
            plugin: f.str("plugin")?,
            topic: f.str("topic")?,
            seq: f.int("seq")? as u64,
            payload: f.bytes("payload"),
        },
        Kind::Ping => Frame::Ping { nonce: f.int("nonce")? as u64 },
        Kind::Pong => Frame::Pong { nonce: f.int("nonce")? as u64 },
        Kind::Want => Frame::Want { name: f.str("plugin")?, hash: f.str("hash")? },
    })
}
