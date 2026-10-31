//! The bridge: frames between two plugin hosts over a remote link.
//!
//! Version 1 rides the control mode connection a `remote-attach` link
//! already holds. The C side moves opaque bytes both ways (a
//! `plugin-bridge` command outbound, a `%bridge` line inbound) and this
//! module does framing, compression, the hello exchange and plugin push.
//!
//! A peer is one connection: on the initiating server it is the remote
//! link (peer id with PGH_PEER_LINK set); on the answering server it is
//! the control client that carries the link. Both ends run this same
//! code; the PGH_PEER_LINK bit says which side pushes plugins.
//!
//! Frame := magic "PGB1", u8 kind, u8 flags (bit 0: body is zstd), u32
//! raw body length, body. The body is a field block with inline (named)
//! keys, because interned ids differ between servers.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};

use std::time::{Duration, Instant};

use tmux_plugin_abi::{
    service_fields, Cursor, EventHeader, EventScope, FieldReader, FieldWriter,
    KeyRef, LoadDescriptor, Role, ValueRef, Version, ABI_VERSION,
};

use crate::ffi::PGH_PEER_LINK;
use crate::hostlog;
use crate::intern;
use crate::registry::PluginState;
use crate::services;
use crate::state::{Delivery, REGISTRY};

pub use tmux_bridge_codec::{
    decode, encode, Frame, HelloPlugin, Kind, COMPRESS_ABOVE, FLAG_ZSTD, MAGIC,
};

/// A pushed plugin stays loaded this long after its peer went down, so a
/// flapping link does not thrash.
pub const PUSH_GRACE: Duration = Duration::from_secs(10 * 60);
/// Server option naming the capabilities a pushed plugin may get.
pub const REMOTE_CAPS_OPTION: &str = "plugin-remote-caps";
/// Server option: may this side fetch a peer's plugin from the url its
/// hello names instead of asking for a push?
pub const REMOTE_FETCH_OPTION: &str = "plugin-remote-fetch";
/// Bridge protocol revision this side speaks. 0 (a hello without the
/// field) pushes every provider after hello; 1 lists hashes and urls in
/// hello and pushes only on `Want`.
pub const BRIDGE_REV: u32 = 1;

/// What this side decided about a peer's copy of one plugin.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Verdict {
    /// The peer's version string as it said hello.
    pub theirs: String,
    pub ok: bool,
}

// ---------------------------------------------------------------------------
// Peers.
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Peer {
    pub id: u32,
    /// The host name: what the C link gave us for a link we made, or the
    /// `hello` host for a client that reached us.
    pub name: String,
    pub up: bool,
    /// We made this link (PGH_PEER_LINK); we push plugins to it.
    pub initiator: bool,
    pub hello: Option<(i32, Vec<HelloPlugin>)>,
    /// The bridge revision the peer's hello announced (0 until then).
    pub bridge: u32,
    pub down_since: Option<Instant>,
    /// Per plugin name: does this side talk to the peer's copy? Filled
    /// from hello with the semver rule, then refined by the plugin's own
    /// `pgh_service_accept`.
    pub verdicts: HashMap<String, Verdict>,
    /// The client that ran remote-attach for this link, for the grant
    /// menu (initiator links only).
    pub menu_client: Option<String>,
}

thread_local! {
    static PEERS: RefCell<HashMap<u32, Peer>> = RefCell::new(HashMap::new());
}

/// Does this side accept the peer's copy of `plugin`? True when the peer
/// has no copy or gave no version (nothing to compare).
pub fn peer_accepts(peer: u32, plugin: &str) -> bool {
    PEERS.with(|p| {
        p.borrow()
            .get(&peer)
            .and_then(|x| x.verdicts.get(plugin))
            .is_none_or(|v| v.ok)
    })
}

/// The peer's version string of `plugin` from its hello, if listed.
pub fn peer_version_of(peer: u32, plugin: &str) -> Option<String> {
    PEERS.with(|p| {
        p.borrow().get(&peer).and_then(|x| {
            x.hello.as_ref().and_then(|(_, list)| {
                list.iter().find(|h| h.name == plugin).map(|h| h.version.clone())
            })
        })
    })
}

fn local_version_of(plugin: &str) -> Option<String> {
    REGISTRY.with(|r| {
        r.borrow()
            .plugins
            .get(plugin)
            .and_then(|d| d.service_version)
            .map(|v| v.to_string())
    })
}

/// The E_VERSION message: "agents: version 0.2.0 on devbox, 0.1.0 here".
pub fn version_message(peer: u32, plugin: &str) -> String {
    let name = peer_name(peer).unwrap_or_else(|| format!("peer-{peer}"));
    let theirs = peer_version_of(peer, plugin).filter(|v| !v.is_empty());
    let mine = local_version_of(plugin);
    match theirs {
        Some(t) => format!(
            "{plugin}: version {t} on {name}, {} here; run tmux update on the older side",
            mine.as_deref().unwrap_or("unknown"),
        ),
        None => format!(
            "{plugin}: no service version on {name} (a build from before versions), {} here; rebuild or update it there",
            mine.as_deref().unwrap_or("unknown"),
        ),
    }
}

/// Decide, for every plugin the peer listed that this side also runs,
/// whether the two copies talk: the semver rule now, the plugin's own
/// `pgh_service_accept` when the queued ask runs.
fn evaluate(peer: u32, plugins: &[HelloPlugin]) {
    let server = peer_name(peer).unwrap_or_else(|| format!("peer-{peer}"));
    for hp in plugins {
        let local = REGISTRY.with(|r| {
            let reg = r.borrow();
            reg.plugins
                .get(&hp.name)
                .filter(|d| d.state == PluginState::Running)
                .map(|d| d.service_version)
        });
        let Some(mine) = local else { continue };
        let theirs = Version::parse(&hp.version);
        let ok = match (mine, theirs) {
            (Some(m), Some(t)) => m.compatible(t),
            // Our copy has a version and theirs has none: theirs is a
            // build from before versions existed, too old to talk to.
            (Some(_), None) => false,
            (None, _) => true,
        };
        PEERS.with(|p| {
            if let Some(entry) = p.borrow_mut().get_mut(&peer) {
                entry.verdicts.insert(
                    hp.name.clone(),
                    Verdict { theirs: hp.version.clone(), ok },
                );
            }
        });
        if !ok {
            hostlog::warn("bridge", &version_message(peer, &hp.name));
        }
        let mut w = FieldWriter::new();
        w.str(KeyRef::Id(intern::intern(service_fields::SERVER)), &server);
        w.str(KeyRef::Id(intern::intern(service_fields::VERSION)), &hp.version);
        w.i64(KeyRef::Id(intern::intern(service_fields::ROLE)), i64::from(hp.role.as_num()));
        crate::events::enqueue_delivery(Delivery::ServiceAccept {
            peer,
            plugin: hp.name.clone(),
            bytes: w.finish(),
        });
    }
}

/// An instance of `plugin` started. On the first one: tell every up peer
/// (the hello now carries the plugin's version, which a pushed plugin
/// could not report before it ran), and judge the copies the peers
/// listed in their hello.
pub fn plugin_started(plugin: &str) {
    let (first, provides) = REGISTRY.with(|r| {
        let reg = r.borrow();
        let n = reg.by_scope.keys().filter(|(p, _)| p == plugin).count();
        let provides = reg.plugins.get(plugin).is_some_and(|d| d.role.provides());
        (n == 1, provides)
    });
    if !first {
        return;
    }
    announce(plugin, provides);
}

/// `plugin` was reloaded: same instances, new bytes. Peers were told about
/// the OLD module and nothing has corrected that - a reload swaps
/// instances in place, so no instance "starts" and [`plugin_started`]
/// never runs. Announce it the same way, so a legacy peer takes the new
/// bytes and a revision-1 peer sees the new hash in the hello and asks
/// for what it wants.
///
/// Unlike a start this does not gate on the instance count: a reload is
/// one event for the whole plugin, and a pane-scoped plugin with sixty
/// instances would never look like "the first" one.
///
/// A peer that dropped its copy while this side was down gets it back
/// here. That is the same state as a fresh link - the peer has no copy of
/// something we provide - and leaving it out would mean a remote whose
/// roster stays empty until the link is bounced.
pub fn plugin_reloaded(plugin: &str) {
    let provides = REGISTRY
        .with(|r| r.borrow().plugins.get(plugin).is_some_and(|d| d.role.provides()));
    announce(plugin, provides);
}

/// Tell the peers about a local plugin: push the bytes to the links we
/// made that cannot ask for them, re-hello everyone else, then judge the
/// copies the peers listed and re-run the service handshake.
fn announce(plugin: &str, provides: bool) {
    if provides {
        // Links we made and that are already up never saw this plugin: it
        // loaded after they connected. Push it now, so a plugin added to
        // the manifest reaches live remotes without a reconnect. Then a
        // fresh hello, so the version handshake runs.
        let ups: Vec<u32> =
            PEERS.with(|p| p.borrow().values().filter(|x| x.up).map(|x| x.id).collect());
        let legacy: Vec<u32> = PEERS.with(|p| {
            p.borrow()
                .values()
                .filter(|x| x.up && x.initiator && x.bridge == 0)
                .map(|x| x.id)
                .collect()
        });
        for peer in legacy {
            push_one(peer, plugin, None);
        }
        if !ups.is_empty() {
            let frame = hello_frame();
            for peer in ups {
                let _ = send(peer, &frame);
            }
        }
    }
    let targets: Vec<(u32, HelloPlugin)> = PEERS.with(|p| {
        p.borrow()
            .values()
            .filter(|x| x.up)
            .filter_map(|x| {
                x.hello.as_ref().and_then(|(_, list)| {
                    list.iter().find(|h| h.name == plugin).map(|h| (x.id, h.clone()))
                })
            })
            .collect()
    });
    for (peer, hp) in targets {
        evaluate(peer, &[hp]);
    }
    // A plugin this side now serves may add (server, plugin) pairs for
    // every up peer; run the handshake for each.
    let ups: Vec<u32> =
        PEERS.with(|p| p.borrow().values().filter(|x| x.up).map(|x| x.id).collect());
    for peer in ups {
        peers_handshake(peer);
    }
}

/// The plugin's own answer from `pgh_service_accept`.
pub fn record_verdict(peer: u32, plugin: &str, ok: bool) {
    let changed = PEERS.with(|p| {
        let mut p = p.borrow_mut();
        let Some(entry) = p.get_mut(&peer) else { return None };
        let Some(v) = entry.verdicts.get_mut(plugin) else { return None };
        let changed = v.ok != ok;
        v.ok = ok;
        Some((changed, v.theirs.clone(), entry.name.clone()))
    });
    if let Some((true, theirs, name)) = changed {
        if ok {
            hostlog::info(
                "bridge",
                &format!("{plugin}: accepts the copy on {name} (version {theirs})"),
            );
        } else {
            hostlog::warn(
                "bridge",
                &format!("{plugin}: rejects the copy on {name} (version {theirs})"),
            );
        }
    }
}

pub fn peer_name(peer: u32) -> Option<String> {
    PEERS.with(|p| p.borrow().get(&peer).map(|x| x.name.clone()))
}

pub fn peer_is_up(peer: u32) -> bool {
    PEERS.with(|p| p.borrow().get(&peer).is_some_and(|x| x.up))
}

/// Did this side make the link to the peer (so its name is an ssh
/// target and its callbacks get a grant prompt)?
pub fn peer_is_initiator(peer: u32) -> bool {
    PEERS.with(|p| p.borrow().get(&peer).is_some_and(|x| x.initiator))
}

/// The plugin names a peer said it runs, from its hello.
pub fn peer_plugin_names(peer: u32) -> Vec<String> {
    PEERS.with(|p| {
        p.borrow()
            .get(&peer)
            .and_then(|x| x.hello.as_ref())
            .map(|(_, list)| list.iter().map(|h| h.name.clone()).collect())
            .unwrap_or_default()
    })
}

/// Remember the client that ran remote-attach for a link, for the menu.
pub fn set_menu_client(peer: u32, client: String) {
    PEERS.with(|p| {
        if let Some(entry) = p.borrow_mut().get_mut(&peer) {
            entry.menu_client = Some(client);
        }
    });
}

fn peer_menu_client(peer: u32) -> Option<String> {
    PEERS.with(|p| p.borrow().get(&peer).and_then(|x| x.menu_client.clone()))
}

/// The peer with this name, an up one first.
pub fn peer_by_name(name: &str) -> Option<u32> {
    PEERS.with(|p| {
        let p = p.borrow();
        let mut best: Option<&Peer> = None;
        for x in p.values() {
            if x.name != name {
                continue;
            }
            if best.is_none_or(|b| !b.up && x.up) {
                best = Some(x);
            }
        }
        best.map(|x| x.id)
    })
}

/// Does the peer run a provider copy of `plugin` that this side accepts?
/// The event router uses it to leave a shadow pane's notifications to
/// the remote's copy instead of firing them twice.
pub fn peer_provides_plugin(peer: u32, plugin: &str) -> bool {
    PEERS.with(|p| {
        p.borrow().get(&peer).is_some_and(|x| {
            x.up
                && x.hello.as_ref().is_some_and(|(_, plugins)| {
                    plugins.iter().any(|h| h.name == plugin && h.role.provides())
                })
                && x.verdicts.get(plugin).is_none_or(|v| v.ok)
        })
    })
}

/// Every peer, for the `servers` import.
pub fn peers() -> Vec<Peer> {
    PEERS.with(|p| {
        let mut v: Vec<Peer> = p.borrow().values().cloned().collect();
        v.sort_by_key(|x| x.id);
        v
    })
}

fn send(peer: u32, frame: &Frame) -> Result<(), String> {
    let Some(vt) = crate::vtable() else {
        return Err("host vtable unavailable".into());
    };
    if !peer_is_up(peer) {
        return Err("peer is down".into());
    }
    let bytes = encode(frame);
    let rc = unsafe { (vt.bridge_send)(peer, bytes.as_ptr(), bytes.len()) };
    if rc != 0 {
        return Err("bridge send failed".into());
    }
    Ok(())
}

pub fn send_call(
    peer: u32,
    call_id: u64,
    plugin: &str,
    method: &str,
    payload: &[u8],
) -> Result<(), String> {
    send(
        peer,
        &Frame::Call {
            call_id,
            plugin: plugin.to_string(),
            method: method.to_string(),
            payload: payload.to_vec(),
        },
    )
}

pub fn send_reply(
    peer: u32,
    call_id: u64,
    page: u32,
    flags: u32,
    payload: &[u8],
) -> Result<(), String> {
    send(peer, &Frame::Reply { call_id, page, flags, payload: payload.to_vec() })
}

pub fn send_cancel(peer: u32, call_id: u64) -> Result<(), String> {
    send(peer, &Frame::Cancel { call_id })
}

pub fn send_subscribe(peer: u32, plugin: &str, topic: &str) -> Result<(), String> {
    send(
        peer,
        &Frame::Subscribe { plugin: plugin.to_string(), topic: topic.to_string() },
    )
}

pub fn send_event(
    peer: u32,
    plugin: &str,
    topic: &str,
    seq: u64,
    payload: &[u8],
) -> Result<(), String> {
    send(
        peer,
        &Frame::Event {
            plugin: plugin.to_string(),
            topic: topic.to_string(),
            seq,
            payload: payload.to_vec(),
        },
    )
}

/// The name this server advertises to peers, and so the `@server` a
/// remote agent addresses it by. For `pgh_peer_name` (the `skill` command
/// prints it in a guide's live block).
pub fn own_name() -> String {
    local_hostname()
}

fn local_hostname() -> String {
    let mut buf = [0u8; 256];
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len()) };
    if rc != 0 {
        return "localhost".into();
    }
    let end = buf.iter().position(|b| *b == 0).unwrap_or(buf.len());
    String::from_utf8_lossy(&buf[..end]).into_owned()
}

/// The capability names this server grants pushed plugins, from the
/// `plugin-remote-caps` server option (comma separated).
fn remote_caps() -> Vec<String> {
    let Some(vt) = crate::vtable() else { return Vec::new() };
    let name = std::ffi::CString::new(REMOTE_CAPS_OPTION).unwrap();
    let mut buf: Vec<u8> = Vec::new();
    let rc = unsafe {
        (vt.get_option)(
            -1,
            0,
            name.as_ptr(),
            crate::abi::collect_sink,
            &mut buf as *mut Vec<u8> as *mut std::ffi::c_void,
        )
    };
    if rc != 0 {
        return Vec::new();
    }
    String::from_utf8_lossy(&buf)
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect()
}

fn hello_frame() -> Frame {
    let providers = services::providers();
    let plugins: Vec<HelloPlugin> = REGISTRY.with(|r| {
        let reg = r.borrow();
        let mut v: Vec<HelloPlugin> = reg
            .plugins
            .values()
            .filter(|d| d.state == PluginState::Running && d.role.provides())
            .map(|d| {
                // Only a plugin of our own is offered for the peer to
                // acquire; one pushed to us is listed for services only.
                let own = d.pushed_by.is_none();
                let descriptor = own.then(|| {
                    serde_json::to_string(&LoadDescriptor {
                        name: d.name.clone(),
                        path: String::new(),
                        scope: d.scope_type,
                        config: d.config.clone(),
                        caps: Vec::new(),
                        role: Role::Provider,
                    })
                    .unwrap_or_default()
                });
                HelloPlugin {
                    name: d.name.clone(),
                    role: d.role,
                    service_version: u32::from(providers.contains(&d.name)),
                    version: d.service_version.map(|v| v.to_string()).unwrap_or_default(),
                    hash: d.hash.to_hex().to_string(),
                    size: std::fs::metadata(&d.path).map(|m| m.len()).unwrap_or(0),
                    url: if own { d.source_url.clone() } else { None },
                    sidecar_url: if own { d.sidecar_url.clone() } else { None },
                    descriptor,
                }
            })
            .collect();
        v.sort_by(|a, b| a.name.cmp(&b.name));
        v
    });
    Frame::Hello {
        abi: ABI_VERSION,
        host: local_hostname(),
        plugins,
        cap_ceiling: remote_caps(),
        bridge: BRIDGE_REV,
    }
}

fn remote_fetch_enabled() -> bool {
    match crate::dispatch::server_option(REMOTE_FETCH_OPTION) {
        Some(v) => v.trim() == "on" || v.trim() == "1",
        None => true,
    }
}

/// Fire `link-up` / `link-down` to subscribed instances.
fn fire_link_event(name: &str, peer: &Peer, plugins: &[HelloPlugin]) {
    let header = EventHeader {
        event_id: intern::intern(name),
        seq: 0,
        scope: EventScope::default(),
    };
    let mut buf = Vec::new();
    header.write(&mut buf);
    let mut w = FieldWriter::new();
    w.str(KeyRef::Id(intern::intern("server")), &peer.name);
    w.i64(KeyRef::Id(intern::intern("id")), i64::from(peer.id));
    let names: Vec<&str> = plugins.iter().map(|p| p.name.as_str()).collect();
    w.json(
        KeyRef::Id(intern::intern("plugins")),
        &serde_json::to_string(&names).unwrap_or_else(|_| "[]".into()),
    );
    buf.extend_from_slice(&w.finish());
    crate::events::enqueue_raw(buf);
}

/// A peer came up (name known for a link we made) or went down.
pub fn state(peer_id: u32, name: Option<String>, up: bool) {
    let initiator = peer_id & PGH_PEER_LINK != 0;
    if up {
        PEERS.with(|p| {
            let mut p = p.borrow_mut();
            let entry = p.entry(peer_id).or_insert_with(|| Peer {
                id: peer_id,
                name: name.clone().unwrap_or_else(|| format!("peer-{peer_id}")),
                up: false,
                initiator,
                hello: None,
                bridge: 0,
                down_since: None,
                verdicts: HashMap::new(),
                menu_client: None,
            });
            if let Some(n) = name {
                entry.name = n;
            }
            entry.up = true;
            entry.down_since = None;
            entry.hello = None;
            entry.verdicts.clear();
        });
        if initiator {
            if let Err(e) = send(peer_id, &hello_frame()) {
                hostlog::debug("bridge", &format!("hello to {peer_id}: {e}"));
            }
        }
        services::peer_up(peer_id);
        return;
    }
    let peer = PEERS.with(|p| {
        let mut p = p.borrow_mut();
        let Some(entry) = p.get_mut(&peer_id) else { return None };
        entry.up = false;
        entry.down_since = Some(Instant::now());
        Some(entry.clone())
    });
    services::peer_down(peer_id);
    if let Some(peer) = peer {
        hostlog::info("bridge", &format!("{} down", peer.name));
        fire_link_event("link-down", &peer, &[]);
    }
}

/// A frame arrived from a peer.
pub fn recv(peer_id: u32, bytes: &[u8]) {
    let initiator = peer_id & PGH_PEER_LINK != 0;
    PEERS.with(|p| {
        let mut p = p.borrow_mut();
        let entry = p.entry(peer_id).or_insert_with(|| Peer {
            id: peer_id,
            name: format!("peer-{peer_id}"),
            up: false,
            initiator,
            hello: None,
            bridge: 0,
            down_since: None,
            verdicts: HashMap::new(),
            menu_client: None,
        });
        // A client that speaks to us is up by definition.
        if !initiator {
            entry.up = true;
            entry.down_since = None;
        }
    });
    let frame = match decode(bytes) {
        Ok(f) => f,
        Err(e) => {
            hostlog::warn("bridge", &format!("bad frame from {peer_id}: {e}"));
            return;
        }
    };
    match frame {
        Frame::Hello { abi, host, plugins, cap_ceiling, bridge } => {
            // A peer says hello again after it loaded a plugin, so its
            // provider list stays current; only the first hello of a
            // connection announces the link. Every hello from a peer that
            // linked to us may list plugins for this side to acquire.
            let (peer, first) = {
                let r = PEERS.with(|p| {
                    let mut p = p.borrow_mut();
                    let entry = p.get_mut(&peer_id)?;
                    let first = entry.hello.is_none();
                    if !initiator {
                        entry.name = host.clone();
                    }
                    entry.hello = Some((abi, plugins.clone()));
                    entry.bridge = bridge;
                    Some((entry.clone(), first))
                });
                let Some(r) = r else { return };
                r
            };
            hostlog::info(
                "bridge",
                &format!(
                    "hello{} from {} (abi {abi}, bridge {bridge}, {} providers, caps {})",
                    if first { "" } else { " again" },
                    peer.name,
                    plugins.len(),
                    cap_ceiling.join(",")
                ),
            );
            evaluate(peer_id, &plugins);
            peers_handshake(peer_id);
            if initiator {
                // A revision-1 peer asks for what it lacks with Want; a
                // revision-0 peer expects every provider pushed now.
                if first && bridge == 0 {
                    if abi >= ABI_VERSION {
                        push_all(peer_id);
                    } else {
                        hostlog::warn(
                            "bridge",
                            &format!(
                                "{}: remote tmux2 is older (abi {abi} < {ABI_VERSION}); run tmux update there",
                                peer.name
                            ),
                        );
                    }
                }
            } else {
                if first {
                    if let Err(e) = send(peer_id, &hello_frame()) {
                        hostlog::debug("bridge", &format!("hello reply: {e}"));
                    }
                }
                acquire_from(peer_id, &plugins);
            }
            if !first {
                return;
            }
            services::peer_up(peer_id);
            fire_link_event("link-up", &peer, &plugins);
        }
        Frame::Push { descriptor, sidecar, hash, wasm } => {
            if let Err(e) = accept_push(peer_id, &descriptor, sidecar.as_deref(), &hash, &wasm) {
                hostlog::error("bridge", &format!("push from {peer_id}: {e}"));
            }
        }
        Frame::Want { name, hash } => {
            push_one(peer_id, &name, Some(&hash));
        }
        Frame::Call { call_id, plugin, method, payload } => {
            services::incoming_call(peer_id, call_id, &plugin, &method, &payload);
        }
        Frame::Reply { call_id, page, flags, payload } => {
            services::incoming_reply(peer_id, call_id, page, flags, &payload);
        }
        Frame::Cancel { call_id } => services::incoming_cancel(peer_id, call_id),
        Frame::Subscribe { plugin, topic } => {
            services::incoming_subscribe(peer_id, &plugin, &topic);
        }
        Frame::Unsubscribe { plugin, topic } => {
            services::incoming_unsubscribe(peer_id, &plugin, &topic);
        }
        Frame::Event { plugin, topic, seq, payload } => {
            services::incoming_event(peer_id, &plugin, &topic, seq, &payload);
        }
        Frame::Ping { nonce } => {
            let _ = send(peer_id, &Frame::Pong { nonce });
        }
        Frame::Pong { .. } => {}
    }
}

/// Reconcile the peer's grant rows and, for an initiator link with new
/// pending pairs, open the grant menu on the client that ran
/// remote-attach.
fn peers_handshake(peer: u32) {
    let new_pending = crate::peers::reconcile(peer);
    if new_pending.is_empty() {
        return;
    }
    let (Some(server), Some(client)) = (peer_name(peer), peer_menu_client(peer)) else {
        return; // rows are pending; `plugin-peers menu` can reopen
    };
    crate::peers::open_menu(&server, &client);
}

/// Send every local provider-capable plugin to a revision-0 peer.
fn push_all(peer: u32) {
    for name in local_pushable() {
        push_one(peer, &name, None);
    }
}

/// The names of the local plugins worth pushing: running, provider-
/// capable and not themselves pushed to us.
fn local_pushable() -> Vec<String> {
    REGISTRY.with(|r| {
        r.borrow()
            .plugins
            .values()
            .filter(|d| {
                d.state == PluginState::Running
                    && d.role.provides()
                    && d.pushed_by.is_none()
            })
            .map(|d| d.name.clone())
            .collect()
    })
}

/// Push one local plugin to a peer. With `want_hash` (a `Want`), the
/// bytes go only when the local module still has that hash: a stale
/// request is dropped, and the peer learns the current hash from the
/// next hello.
fn push_one(peer: u32, name: &str, want_hash: Option<&str>) {
    let def: Option<(std::path::PathBuf, LoadDescriptor)> = REGISTRY.with(|r| {
        let reg = r.borrow();
        reg.plugins.get(name).filter(|d| {
            d.state == PluginState::Running
                && d.role.provides()
                && d.pushed_by.is_none()
                && want_hash.is_none_or(|h| d.hash.to_hex().as_str() == h)
        }).map(|d| {
            (
                d.path.clone(),
                LoadDescriptor {
                    name: d.name.clone(),
                    path: String::new(),
                    scope: d.scope_type,
                    config: d.config.clone(),
                    caps: Vec::new(),
                    role: Role::Provider,
                },
            )
        })
    });
    let Some((path, desc)) = def else {
        if want_hash.is_some() {
            hostlog::debug("bridge", &format!("want {name} from peer {peer}: no such module now"));
        }
        return;
    };
    let name = desc.name.clone();
    let wasm = match std::fs::read(&path) {
        Ok(b) => b,
        Err(e) => {
            hostlog::warn("bridge", &format!("push {name}: {}: {e}", path.display()));
            return;
        }
    };
    let sidecar = std::fs::read_to_string(path.with_extension("toml")).ok();
    let frame = Frame::Push {
        descriptor: serde_json::to_string(&desc).unwrap_or_default(),
        sidecar,
        hash: blake3::hash(&wasm).to_hex().to_string(),
        wasm,
    };
    match send(peer, &frame) {
        Ok(()) => hostlog::info("bridge", &format!("pushed {name} to peer {peer}")),
        Err(e) => hostlog::warn("bridge", &format!("push {name}: {e}")),
    }
}

/// A pushed module arrived: check the hash, store it in the cache and
/// load it as a provider with the grants `plugin-remote-caps` allows.
fn accept_push(
    peer: u32,
    descriptor: &str,
    sidecar: Option<&str>,
    hash: &str,
    wasm: &[u8],
) -> Result<(), String> {
    let hash = crate::cas::normalize_hash(hash)?;
    if crate::cas::hash_bytes(wasm) != hash {
        return Err("wasm hash mismatch".into());
    }
    let (_, path) = crate::cas::put(wasm, sidecar)?;
    load_pushed(peer, descriptor, path, "pushed")
}

/// Load a peer's plugin from `path` (in the cache) as a provider with the
/// `plugin-remote-caps` grants. A plugin this server loaded itself stays
/// as it is: its owner chose its role and grants, and it already answers
/// the peer's calls, since hello lists it as a provider.
fn load_pushed(peer: u32, descriptor: &str, path: std::path::PathBuf, how: &str) -> Result<(), String> {
    let mut desc: LoadDescriptor =
        serde_json::from_str(descriptor).map_err(|e| format!("descriptor: {e}"))?;
    if desc.name.is_empty()
        || desc.name.contains('/')
        || desc.name.contains('\\')
        || desc.name.starts_with('.')
    {
        return Err(format!("bad plugin name {:?}", desc.name));
    }
    let peer_name = peer_name(peer).unwrap_or_else(|| format!("peer-{peer}"));
    let own = REGISTRY.with(|r| {
        let reg = r.borrow();
        reg.plugins
            .get(&desc.name)
            .map(|d| d.pushed_by.is_none())
            .unwrap_or(false)
    });
    if own {
        hostlog::info("bridge", &format!("{} from {peer_name}: kept the local plugin", desc.name));
        return Ok(());
    }
    desc.path = path.to_string_lossy().into_owned();
    desc.role = Role::Provider;
    desc.caps = remote_caps();
    let name = desc.name.clone();
    let outcome = crate::reload::upsert(desc)?;
    REGISTRY.with(|r| {
        let mut reg = r.borrow_mut();
        if let Some(def) = reg.plugins.get_mut(&name) {
            def.managed = false;
            def.pushed_by = Some(peer);
            if def.caps.flags == crate::caps::DEFAULT_CAPS {
                hostlog::warn(
                    &name,
                    &format!(
                        "pushed plugin has only the default capabilities; widen {REMOTE_CAPS_OPTION} on this server"
                    ),
                );
            }
        }
    });
    hostlog::info("bridge", &format!("{name} from {peer_name} ({how}): {outcome}"));
    // The peer hears about the new provider when its first instance
    // starts (plugin_started), with the version that instance reports.
    Ok(())
}

thread_local! {
    /// (plugin, hash) pairs this side already asked its registry about
    /// because a peer runs them, so a hello storm asks once.
    static ADOPT_ASKED: RefCell<HashSet<(String, String)>> = RefCell::new(HashSet::new());
}

/// A peer that linked to us listed its providers: get the ones we lack.
/// For each, in order: a copy with the same hash already runs (nothing);
/// the bytes are in the cache (load them); the hello names a url and
/// `plugin-remote-fetch` is on (fetch, then load); else ask for a push.
/// An own copy is never replaced; a newer one on the peer may move this
/// side's own registry lock instead (manifest::adopt_from_peer).
fn acquire_from(peer: u32, plugins: &[HelloPlugin]) {
    let peer_name = peer_name(peer).unwrap_or_else(|| format!("peer-{peer}"));
    for hp in plugins {
        if !hp.role.provides() || hp.hash.is_empty() {
            continue; // a revision-0 peer pushes on its own
        }
        let Some(descriptor) = hp.descriptor.clone() else { continue };
        let local = REGISTRY.with(|r| {
            r.borrow()
                .plugins
                .get(&hp.name)
                .map(|d| (d.pushed_by.is_none(), d.hash.to_hex().to_string(), d.manifest.clone(), d.service_version))
        });
        match local {
            Some((true, mine, manifest, my_version)) => {
                if mine != hp.hash {
                    own_copy_differs(&peer_name, hp, manifest, my_version);
                }
                continue;
            }
            Some((false, mine, _, _)) if mine == hp.hash => {
                // The same pushed copy runs; the peer may be a new
                // connection of the same server, so it owns it now (the
                // sweep unloads a pushed plugin when its peer stays down).
                REGISTRY.with(|r| {
                    if let Some(d) = r.borrow_mut().plugins.get_mut(&hp.name) {
                        d.pushed_by = Some(peer);
                    }
                });
                continue;
            }
            _ => {}
        }
        let name = hp.name.clone();
        if crate::cas::has(&hp.hash) {
            match crate::cas::path_for(&hp.hash) {
                Ok(path) => {
                    hostlog::info("bridge", &format!("{name} from {peer_name}: cache hit"));
                    if let Err(e) = load_pushed(peer, &descriptor, path, "cached") {
                        hostlog::error("bridge", &format!("{name} from {peer_name}: {e}"));
                    }
                }
                Err(e) => hostlog::error("bridge", &format!("{name}: {e}")),
            }
            continue;
        }
        if let (Some(url), true) = (&hp.url, remote_fetch_enabled()) {
            hostlog::info("bridge", &format!("{name} from {peer_name}: fetching {url}"));
            let hash = hp.hash.clone();
            let want = Frame::Want { name: name.clone(), hash: hash.clone() };
            let pn = peer_name.clone();
            crate::fetch::fetch_module(
                url,
                hash,
                hp.sidecar_url.clone(),
                Box::new(move |res| match res {
                    Ok(path) => {
                        if let Err(e) = load_pushed(peer, &descriptor, path, "fetched") {
                            hostlog::error("bridge", &format!("{name} from {pn}: {e}"));
                        }
                    }
                    Err(e) => {
                        hostlog::warn("bridge", &format!("{name} from {pn}: fetch failed ({e}); asking for a push"));
                        let _ = send(peer, &want);
                    }
                }),
            );
            continue;
        }
        hostlog::info("bridge", &format!("{name} from {peer_name}: want {} bytes", hp.size));
        if let Err(e) = send(peer, &Frame::Want { name: name.clone(), hash: hp.hash.clone() }) {
            hostlog::warn("bridge", &format!("want {name}: {e}"));
        }
    }
}

/// The peer runs other bytes of a plugin this side loaded itself. Log
/// it; when the peer's version is newer and a manifest with a registry
/// entry manages the own copy, ask that registry once whether it carries
/// the peer's build, and move the lock if so.
fn own_copy_differs(
    peer_name: &str,
    hp: &HelloPlugin,
    manifest: Option<std::path::PathBuf>,
    my_version: Option<Version>,
) {
    let theirs = Version::parse(&hp.version);
    let newer = match (theirs, my_version) {
        (Some(t), Some(m)) => t > m,
        _ => false,
    };
    let mine = my_version.map(|v| v.to_string()).unwrap_or_else(|| "unknown".into());
    let theirs_text = if hp.version.is_empty() { "an unversioned build" } else { &hp.version };
    let Some(manifest) = manifest.filter(|_| newer) else {
        hostlog::info(
            &hp.name,
            &format!("{peer_name} runs {theirs_text} ({}), {mine} here; keeping the local copy", &hp.hash[..8.min(hp.hash.len())]),
        );
        return;
    };
    let key = (hp.name.clone(), hp.hash.clone());
    let asked = ADOPT_ASKED.with(|a| !a.borrow_mut().insert(key));
    if asked {
        return;
    }
    crate::manifest::adopt_from_peer(&manifest, &hp.name, &hp.hash, peer_name, theirs_text);
}

/// Unload pushed plugins whose peer stayed down past the grace period and
/// forget such peers. Called from every drain.
pub fn sweep() {
    let now = Instant::now();
    let stale: Vec<u32> = PEERS.with(|p| {
        p.borrow()
            .values()
            .filter(|x| {
                !x.up && x.down_since.is_some_and(|t| now.duration_since(t) > PUSH_GRACE)
            })
            .map(|x| x.id)
            .collect()
    });
    if stale.is_empty() {
        return;
    }
    let doomed: Vec<String> = REGISTRY.with(|r| {
        r.borrow()
            .plugins
            .values()
            .filter(|d| d.pushed_by.is_some_and(|p| stale.contains(&p)))
            .map(|d| d.name.clone())
            .collect()
    });
    for name in doomed {
        hostlog::info(&name, "pushed by a peer that stayed down; unloading");
        REGISTRY.with(|r| r.borrow_mut().unload(&name));
    }
    PEERS.with(|p| {
        let mut p = p.borrow_mut();
        for id in stale {
            if p.get(&id).is_some_and(|x| !x.initiator) {
                p.remove(&id);
            }
        }
    });
}

/// Serialize the server list for the `servers` import: the local server
/// first, then every peer, each with its version of `plugin` and this
/// side's verdict on it.
pub fn servers_record(plugin: &str) -> Vec<u8> {
    use tmux_plugin_abi::ServerInfo;

    // A client that never said hello (the phone's adapter) only makes
    // calls: it is nobody's server, and no plugin should hand it work.
    let peers: Vec<Peer> = peers()
        .into_iter()
        .filter(|p| p.initiator || p.hello.is_some())
        .collect();
    let mine = local_version_of(plugin).unwrap_or_default();
    let mut out = Vec::new();
    out.extend_from_slice(&(1 + peers.len() as u32).to_le_bytes());
    ServerInfo::local(&mine).emit(&mut out);
    for p in peers {
        let version = p
            .hello
            .as_ref()
            .and_then(|(_, list)| list.iter().find(|h| h.name == plugin))
            .map(|h| h.version.clone())
            .unwrap_or_default();
        let accepted = p.verdicts.get(plugin).is_none_or(|v| v.ok);
        let linked = p.initiator;
        ServerInfo {
            id: p.id,
            name: p.name,
            up: p.up,
            local: false,
            version,
            accepted,
            linked,
        }
        .emit(&mut out);
    }
    out
}

#[allow(dead_code)]
fn _cursor_is_used(_: Cursor<'_>) {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_round_trip() {
        let frames = vec![
            Frame::Hello {
                abi: 1,
                host: "devbox".into(),
                plugins: vec![HelloPlugin {
                    name: "agents".into(),
                    role: Role::Both,
                    service_version: 1,
                    version: "0.1.0".into(),
                    hash: "ab".repeat(32),
                    size: 1234,
                    url: Some("https://x/agents.wasm".into()),
                    sidecar_url: None,
                    descriptor: Some("{}".into()),
                }],
                cap_ceiling: vec!["db".into()],
                bridge: BRIDGE_REV,
            },
            Frame::Want { name: "agents".into(), hash: "ab".repeat(32) },
            Frame::Push {
                descriptor: "{}".into(),
                sidecar: None,
                hash: "00".into(),
                wasm: vec![0, 1, 2],
            },
            Frame::Call {
                call_id: 7,
                plugin: "a".into(),
                method: "m".into(),
                payload: b"hi".to_vec(),
            },
            Frame::Reply { call_id: 7, page: 2, flags: 1, payload: vec![] },
            Frame::Cancel { call_id: 9 },
            Frame::Subscribe { plugin: "a".into(), topic: "t".into() },
            Frame::Unsubscribe { plugin: "a".into(), topic: "t".into() },
            Frame::Event { plugin: "a".into(), topic: "t".into(), seq: 3, payload: vec![9] },
            Frame::Ping { nonce: 1 },
            Frame::Pong { nonce: 1 },
        ];
        for f in frames {
            let bytes = encode(&f);
            assert_eq!(decode(&bytes).unwrap(), f, "{f:?}");
        }
    }

    #[test]
    fn old_hello_reads_as_revision_zero() {
        // A revision-0 peer sends no `bridge` field and bare plugin
        // entries; both must decode with the new defaults.
        let mut w = FieldWriter::new();
        w.i64(KeyRef::Name("abi"), 1);
        w.str(KeyRef::Name("host"), "old");
        w.json(KeyRef::Name("plugins"), r#"[{"name":"agents","role":"both"}]"#);
        w.json(KeyRef::Name("caps"), "[]");
        let body = w.finish();
        let mut bytes = Vec::new();
        bytes.extend_from_slice(MAGIC);
        bytes.push(Kind::Hello as u8);
        bytes.push(0);
        bytes.extend_from_slice(&(body.len() as u32).to_le_bytes());
        bytes.extend_from_slice(&body);
        match decode(&bytes).unwrap() {
            Frame::Hello { bridge, plugins, .. } => {
                assert_eq!(bridge, 0);
                assert_eq!(plugins.len(), 1);
                assert_eq!(plugins[0].hash, "");
                assert_eq!(plugins[0].descriptor, None);
            }
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn big_frames_compress() {
        let f = Frame::Push {
            descriptor: "{}".into(),
            sidecar: Some("x".repeat(100)),
            hash: "00".into(),
            wasm: vec![7u8; 100_000],
        };
        let bytes = encode(&f);
        assert_eq!(bytes[5] & FLAG_ZSTD, FLAG_ZSTD);
        assert!(bytes.len() < 10_000, "{}", bytes.len());
        assert_eq!(decode(&bytes).unwrap(), f);
        assert!(decode(b"junk").is_err());
    }
}
