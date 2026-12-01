//! The agent graph (new in graphcore): agents as nodes clustered by project,
//! one hub pseudo-node per project in the simulation, a camera, and the
//! scene each frame hands the renderer.
//!
//! Layout forces (d3 semantics, force_graph.rs):
//! - many-body: agents repel a little, hubs a lot (more with more agents),
//!   so clusters push apart while their own agents stay close;
//! - link: each agent to its hub;
//! - anchor (forceX/forceY): each agent toward its hub's position, each hub
//!   weakly toward the origin, so clusters neither scatter nor drift off;
//! - center and collide as in the original.
//!
//! Positions are kept by id across `set_nodes`: an update adds and drops
//! nodes and reheats gently; the layout never restarts from scratch.

use std::collections::HashMap;

use crate::blob::Blob;
use crate::cards::Card;
use crate::flames::Flame;
use crate::sparks::SparkSystem;
use crate::edges::Edge;
use crate::force_graph::{ALPHA_MIN, Anchor, ForceGraph, ForceLink, ForceNode};
use crate::math::{float2, float4};
use crate::nodes::Node;
use crate::render::Scene;

pub const FLAG_UNREAD: u32 = 1;
pub const FLAG_NEEDS_INPUT: u32 = 2;
pub const FLAG_WORKING: u32 = 4;
pub const FLAG_ENDED: u32 = 8;
pub const FLAG_HIGHLIGHT: u32 = 16;

/// Answers of `frame`/`animating`: what still moves.
pub const ANIM_MOTION: u32 = 1;
pub const ANIM_AMBIENT: u32 = 2;
/// A working agent's flame burns on screen: draw steadily (60 fps is enough).
pub const ANIM_FLAME: u32 = 4;

// Cards style: optimizing-compilers' basic-block look, values from its
// source (gui_main.rs at 2x: `FONT_SIZE * dpi_scale` but unscaled pixel
// padding, so on the Retina capture every pixel value below is halved to
// a 16-unit font; then the phone takes one factor, CARD_SCALE, for all).
//
//   value                    original (px @2x)        here (units @1x)   source
//   node font                Iosevka Aile Bold 16pt   16                 gui_main.rs:154,161,701-702
//   line height              fontstash lineh 1.25em   20                 gui_main.rs:703 (hhea 965/-215/70)
//   padding (each side)      16                       8                  gui_main.rs:707,753-754,1248
//   corner radius            8                        4                  gui_main.rs:794
//   fill                     #313147, alpha 1         same               gui_main.rs:795
//   border                   #4b4b6d, 4 px            2                  shaders/rounded_rect.glsl:153,155
//   edge                     #b8c1ea x 0.25 alpha, 10 5                  gui_main.rs:66,822; shaders/edge.glsl:178,182
//   background               #14141d                  same               gui_main.rs:1407
//   caption font             Iosevka Regular (mono)   16                 gui_main.rs:159,1266 (set_font mono)
//   caption colour           #e9ecff                  same               dataflow_anim.rs:1078
//   caption baseline gap     24 above the node top    12                 dataflow_anim.rs:81,1068
//   text default             #e9ecff                  same               syntax_highlighter.rs:57
//   keyword / number / ==    #55b6d4 #f2a36f #b69bf1  same               syntax_highlighter.rs:52,54,55
//   operator / label         #9cdafa #676785          same               syntax_highlighter.rs:56,58
//
// The card's size comes from its text (the app measures it, NodeSpec::size);
// these are the defaults before it has.
pub const CARD_SCALE: f32 = 0.75;
pub const CARD_W: f32 = 150.0;
pub const CARD_H: f32 = (2.0 * 20.0 + 2.0 * 8.0) * CARD_SCALE;
const CARD_CORNER: f32 = 4.0 * CARD_SCALE;
const CARD_BORDER: f32 = 2.0 * CARD_SCALE;
const CARD_EDGE: f32 = 5.0 * CARD_SCALE;
const CARD_FILL: [f32; 4] = [0x31 as f32 / 255.0, 0x31 as f32 / 255.0, 0x47 as f32 / 255.0, 1.0];
const CARD_LINE: [f32; 3] = [0x4b as f32 / 255.0, 0x4b as f32 / 255.0, 0x6d as f32 / 255.0];
const CARD_EDGE_COLOR: [f32; 3] = [0xb8 as f32 / 255.0, 0xc1 as f32 / 255.0, 0xea as f32 / 255.0];
const CARD_BACKGROUND: [f32; 4] = [0x14 as f32 / 255.0, 0x14 as f32 / 255.0, 0x1d as f32 / 255.0, 1.0];
/// Room kept around a card: the caption above (gap + its line), a margin.
const CARD_ROOM: (f32, f32) = (10.0 * CARD_SCALE, 22.0 * CARD_SCALE);

/// How agents are drawn: glowing discs in blobs, or the original video's
/// rounded-rectangle cards on plain edges.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Style {
    Orbs,
    Cards,
}

pub const MIN_ZOOM: f32 = 0.08;
pub const MAX_ZOOM: f32 = 5.0;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct NodeSpec {
    pub id: u64,
    pub cluster: u32,
    pub color: [f32; 4],
    pub radius: f32,
    pub flags: u32,
    /// Cards style: the card's size in world units, from its text (0: default).
    pub size: [f32; 2],
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ClusterSpec {
    pub id: u32,
    pub color: [f32; 4],
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
enum Slot {
    Hub(u32),
    Agent(u64),
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Camera {
    /// The world point at the view's centre.
    pub cx: f32,
    pub cy: f32,
    /// Points per world unit.
    pub zoom: f32,
}

/// Where a node or cluster is on screen, in points.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
#[repr(C)]
pub struct ScreenPoint {
    pub id: u64,
    pub x: f32,
    pub y: f32,
    pub radius: f32,
    pub count: u32,
    /// Half the node's box (a card's, or a disc's radius both ways).
    pub half_w: f32,
    pub half_h: f32,
}

pub struct Graph {
    pub sim: ForceGraph,
    slots: Vec<Slot>,
    specs: HashMap<u64, NodeSpec>,
    clusters: HashMap<u32, ClusterSpec>,
    index: HashMap<u64, usize>,
    hubs: HashMap<u32, usize>,
    counts: HashMap<u32, usize>,
    /// When an agent's state last changed: a beam runs down its edge.
    beams: HashMap<u64, f32>,
    pub camera: Camera,
    camera_target: Option<Camera>,
    /// Keep the whole graph in view until the user moves the camera.
    pub follow: bool,
    pub width: f32,
    pub height: f32,
    pub scale: f32,
    drag: Option<usize>,
    time: f32,
    last: Option<f64>,
    seed: u32,
    pub background: [f32; 4],
    pub style: Style,
    sparks: SparkSystem,
    /// Embers rising off working agents' flames.
    embers: SparkSystem,
    ember_accum: f32,
    ember_turn: usize,
    /// Flames in the fire palette instead of the status colour.
    pub fire_palette: bool,
    /// Agents whose state changed since the last frame: a burst each.
    bursts: Vec<u64>,
    /// Packets along an edge between two agents (a mailbox message, later):
    /// from, to, start time.
    comets: Vec<(u64, u64, f32)>,
    last_clusters: Vec<ClusterSpec>,
    last_nodes: Vec<NodeSpec>,
}

fn hash(mut x: u64) -> u32 {
    x ^= x >> 33;
    x = x.wrapping_mul(0xff51afd7ed558ccd);
    x ^= x >> 33;
    (x & 0xffff_ffff) as u32
}

impl Default for Graph {
    fn default() -> Self {
        Self::new()
    }
}

impl Graph {
    pub fn new() -> Self {
        let mut sim = ForceGraph::new();
        sim.time_step = 1.0 / 120.0;
        if let Some(many) = sim.many_body.as_mut() {
            many.strength = -40.0;
        }
        Self {
            sim,
            slots: Vec::new(),
            specs: HashMap::new(),
            clusters: HashMap::new(),
            index: HashMap::new(),
            hubs: HashMap::new(),
            counts: HashMap::new(),
            beams: HashMap::new(),
            camera: Camera { cx: 0.0, cy: 0.0, zoom: 1.0 },
            camera_target: None,
            follow: true,
            width: 0.0,
            height: 0.0,
            scale: 1.0,
            drag: None,
            time: 0.0,
            last: None,
            seed: 1,
            background: [0.063, 0.063, 0.09, 1.0],
            style: Style::Orbs,
            sparks: SparkSystem::new(),
            embers: {
                let mut e = SparkSystem::new();
                e.color = float4(1.0 * 2.6, 0.55 * 2.6, 0.12 * 2.6, 1.0);
                e.gravity = -35.0;
                e.width = 1.1;
                e
            },
            ember_accum: 0.0,
            ember_turn: 0,
            fire_palette: true,
            bursts: Vec::new(),
            comets: Vec::new(),
            last_clusters: Vec::new(),
            last_nodes: Vec::new(),
        }
    }

    fn link_distance(&self, count: usize) -> f32 {
        match self.style {
            Style::Orbs => 24.0 + 8.0 * (count as f32).sqrt(),
            Style::Cards => 50.0 + 22.0 * (count as f32).sqrt(),
        }
    }

    /// A node's half box in world units.
    fn half(&self, slot: &Slot, node: &ForceNode) -> (f32, f32) {
        match (self.style, slot) {
            (Style::Cards, Slot::Agent(id)) => self.card_half(*id),
            (_, Slot::Agent(id)) => {
                let r = self.specs.get(id).map(|s| s.radius).unwrap_or(node.radius);
                (r, r)
            }
            (_, Slot::Hub(_)) => (3.0, 3.0),
        }
    }

    /// Half a card in world units: its text's size, or the default.
    fn card_half(&self, id: u64) -> (f32, f32) {
        match self.specs.get(&id) {
            Some(spec) if spec.size[0] > 0.0 && spec.size[1] > 0.0 => (spec.size[0] * 0.5, spec.size[1] * 0.5),
            _ => (CARD_W * 0.5, CARD_H * 0.5),
        }
    }

    /// Switch styles: same positions, the forces re-sized, a warm restart.
    pub fn set_style(&mut self, style: Style) {
        if style == self.style {
            return;
        }
        self.style = style;
        let (clusters, nodes) = (self.last_clusters.clone(), self.last_nodes.clone());
        if !nodes.is_empty() {
            self.set_nodes(&clusters, &nodes);
            // The camera stays where it is: the layout spreads around it.
            let alpha = self.sim.alpha().max(0.6);
            self.sim.set_alpha(alpha);
        }
    }

    /// A packet travels the edge from one agent to another (the hook for
    /// mailbox messages; nothing calls it yet).
    pub fn comet(&mut self, from: u64, to: u64) {
        if self.index.contains_key(&from) && self.index.contains_key(&to) {
            self.comets.push((from, to, self.time));
        }
    }

    fn rand(&mut self) -> f32 {
        self.seed = self.seed.wrapping_mul(1664525).wrapping_add(1013904223);
        self.seed as f32 / u32::MAX as f32
    }

    /// Replace every node, keeping the position of each id seen before.
    pub fn set_nodes(&mut self, clusters: &[ClusterSpec], nodes: &[NodeSpec]) {
        let first = self.slots.is_empty();
        let old: HashMap<Slot, ForceNode> =
            self.slots.iter().copied().zip(self.sim.nodes.iter().cloned()).collect();
        let dragged = self.drag.map(|i| self.slots[i]);

        let mut counts: HashMap<u32, usize> = HashMap::new();
        for node in nodes {
            *counts.entry(node.cluster).or_default() += 1;
        }
        // Clusters in the order given, only those with agents.
        let mut order: Vec<u32> = clusters.iter().map(|c| c.id).filter(|id| counts.contains_key(id)).collect();
        for node in nodes {
            if !order.contains(&node.cluster) {
                order.push(node.cluster);
            }
        }

        let extent = old.values().map(|n| (n.x * n.x + n.y * n.y).sqrt()).fold(0.0f32, f32::max);
        let golden = std::f32::consts::PI * (3.0 - 5.0f32.sqrt());
        let mut slots = Vec::new();
        let mut sim_nodes: Vec<ForceNode> = Vec::new();
        let mut hubs = HashMap::new();
        let mut structural = first;
        for (i, &cluster) in order.iter().enumerate() {
            let n = counts[&cluster];
            let slot = Slot::Hub(cluster);
            let mut node = match old.get(&slot) {
                Some(node) => node.clone(),
                None => {
                    structural = true;
                    let (r, a) = if first {
                        (90.0 * (0.5 + i as f32).sqrt(), i as f32 * golden)
                    } else {
                        (extent + 90.0, self.rand() * std::f32::consts::TAU)
                    };
                    ForceNode::new(r * a.cos(), r * a.sin())
                }
            };
            node.radius = 14.0;
            node.strength = Some(match self.style {
                Style::Orbs => -(170.0 + 35.0 * n as f32),
                Style::Cards => -(320.0 + 130.0 * n as f32),
            });
            node.half = None;
            node.anchor = Some(self.hub_anchor());
            hubs.insert(cluster, sim_nodes.len());
            slots.push(slot);
            sim_nodes.push(node);
        }
        let mut links = Vec::new();
        let mut within: HashMap<u32, usize> = HashMap::new();
        let mut beams = std::mem::take(&mut self.beams);
        for spec in nodes {
            let hub = hubs[&spec.cluster];
            let k = within.entry(spec.cluster).or_default();
            *k += 1;
            let distance = self.link_distance(counts[&spec.cluster]);
            let slot = Slot::Agent(spec.id);
            let mut node = match old.get(&slot) {
                Some(node) => {
                    // Moved to another project: same place, new pull.
                    if self.specs.get(&spec.id).map(|s| s.cluster) != Some(spec.cluster) {
                        structural = true;
                    }
                    node.clone()
                }
                None => {
                    structural = true;
                    let (hx, hy) = (sim_nodes[hub].x, sim_nodes[hub].y);
                    let a = *k as f32 * golden + self.rand() * 0.3;
                    ForceNode::new(hx + distance * a.cos(), hy + distance * a.sin())
                }
            };
            if let Some(prev) = self.specs.get(&spec.id) {
                let state = FLAG_NEEDS_INPUT | FLAG_WORKING | FLAG_ENDED;
                if prev.flags & state != spec.flags & state || prev.color != spec.color {
                    beams.insert(spec.id, self.time);
                    self.bursts.push(spec.id);
                }
            }
            match self.style {
                Style::Orbs => {
                    node.radius = spec.radius + 5.0;
                    node.strength = None;
                    node.half = None;
                }
                Style::Cards => {
                    // Room around each card: its caption above, a gap.
                    let (w, h) = if spec.size[0] > 0.0 { (spec.size[0], spec.size[1]) } else { (CARD_W, CARD_H) };
                    node.radius = w * 0.5;
                    node.strength = Some(-90.0);
                    node.half = Some((w * 0.5 + CARD_ROOM.0, h * 0.5 + CARD_ROOM.1));
                }
            }
            node.anchor = Some(Anchor { node: Some(hub), x: 0.0, y: 0.0, strength: 0.1, strength_y: None });
            links.push(ForceLink::new(hub, sim_nodes.len()).with_distance(distance).with_strength(0.5));
            slots.push(slot);
            sim_nodes.push(node);
        }
        if slots.len() != self.slots.len() {
            structural = true;
        }
        beams.retain(|id, _| nodes.iter().any(|n| n.id == *id));
        self.beams = beams;

        self.sim.replace(sim_nodes, links);
        self.drag = dragged.and_then(|slot| slots.iter().position(|s| *s == slot));
        self.index = slots
            .iter()
            .enumerate()
            .filter_map(|(i, s)| if let Slot::Agent(id) = s { Some((*id, i)) } else { None })
            .collect();
        self.slots = slots;
        self.hubs = hubs;
        self.counts = counts;
        self.specs = nodes.iter().map(|n| (n.id, *n)).collect();
        self.clusters = clusters.iter().map(|c| (c.id, *c)).collect();
        self.last_clusters = clusters.to_vec();
        self.last_nodes = nodes.to_vec();
        self.comets.retain(|(a, b, _)| self.index.contains_key(a) && self.index.contains_key(b));

        if first && !self.slots.is_empty() {
            // Most of the settling happens before the first frame: the
            // graph opens nearly laid out, then eases into place.
            self.sim.set_alpha(1.0);
            for _ in 0..160 {
                self.sim.tick();
            }
            self.fit(None, false);
        } else if structural {
            let alpha = self.sim.alpha().max(0.3);
            self.sim.set_alpha(alpha);
        }
    }

    /// Hubs drift toward the origin, harder across the narrow side of the
    /// view, so the clusters fill a tall phone as well as a wide window.
    fn hub_anchor(&self) -> Anchor {
        let base = 0.04;
        let aspect = if self.width > 0.0 && self.height > 0.0 { self.height / self.width } else { 1.0 };
        let (sx, sy) = if aspect >= 1.0 {
            (base * aspect.min(3.0), base)
        } else {
            (base, base / aspect.max(1.0 / 3.0))
        };
        Anchor { node: None, x: 0.0, y: 0.0, strength: sx, strength_y: Some(sy) }
    }

    pub fn resize(&mut self, width: f32, height: f32, scale: f32) {
        let old_aspect = if self.width > 0.0 { self.height / self.width } else { 0.0 };
        let aspect = if width > 0.0 { height / width } else { 0.0 };
        self.width = width;
        self.height = height;
        self.scale = scale.max(1.0);
        // Folded to unfolded (or a window reshaped): re-aim the hubs, warm up.
        if (aspect - old_aspect).abs() > 0.25 {
            let anchor = self.hub_anchor();
            for (slot, node) in self.slots.iter().zip(self.sim.nodes.iter_mut()) {
                if matches!(slot, Slot::Hub(_)) {
                    node.anchor = Some(anchor);
                }
            }
            if !self.slots.is_empty() && old_aspect > 0.0 {
                let alpha = self.sim.alpha().max(0.3);
                self.sim.set_alpha(alpha);
                self.follow = true;
            }
        }
        if self.follow {
            self.fit(None, false);
        }
    }

    pub fn to_screen(&self, x: f32, y: f32) -> (f32, f32) {
        let c = self.camera;
        ((x - c.cx) * c.zoom + self.width * 0.5, (y - c.cy) * c.zoom + self.height * 0.5)
    }

    pub fn to_world(&self, x: f32, y: f32) -> (f32, f32) {
        let c = self.camera;
        ((x - self.width * 0.5) / c.zoom + c.cx, (y - self.height * 0.5) / c.zoom + c.cy)
    }

    /// The user moved the camera: stop following, stop any fit.
    pub fn pan(&mut self, dx: f32, dy: f32) {
        self.follow = false;
        self.camera_target = None;
        self.camera.cx -= dx / self.camera.zoom;
        self.camera.cy -= dy / self.camera.zoom;
    }

    /// Zoom by `factor` keeping the world point under (x, y) still.
    pub fn zoom_at(&mut self, factor: f32, x: f32, y: f32) {
        self.follow = false;
        self.camera_target = None;
        let (wx, wy) = self.to_world(x, y);
        self.camera.zoom = (self.camera.zoom * factor).clamp(MIN_ZOOM, MAX_ZOOM);
        let (sx, sy) = self.to_screen(wx, wy);
        self.camera.cx += (sx - x) / self.camera.zoom;
        self.camera.cy += (sy - y) / self.camera.zoom;
    }

    pub fn set_camera(&mut self, camera: Camera) {
        self.follow = false;
        self.camera_target = None;
        self.camera = camera;
    }

    /// Frame every node, or one cluster's.
    pub fn fit(&mut self, cluster: Option<u32>, animate: bool) {
        if cluster.is_none() {
            self.follow = !animate || self.follow;
        } else {
            self.follow = false;
        }
        let mut min = (f32::MAX, f32::MAX);
        let mut max = (f32::MIN, f32::MIN);
        for (slot, node) in self.slots.iter().zip(&self.sim.nodes) {
            let keep = match (cluster, slot) {
                (None, _) => true,
                (Some(c), Slot::Hub(h)) => *h == c,
                (Some(c), Slot::Agent(id)) => self.specs.get(id).map(|s| s.cluster) == Some(c),
            };
            if keep {
                // Orbs: the blob reaches past the disc (see `scene`).
                let (rx, ry) = match (self.style, slot) {
                    (Style::Orbs, Slot::Agent(id)) => {
                        let n = self.specs.get(id).and_then(|s| self.counts.get(&s.cluster)).copied().unwrap_or(1);
                        let r = self.link_distance(n) * 0.55 + 22.0;
                        (r, r)
                    }
                    (Style::Cards, Slot::Agent(id)) => {
                        let (hw, hh) = self.card_half(*id);
                        (hw + 6.0, hh + CARD_ROOM.1)
                    }
                    (_, Slot::Hub(_)) => (node.radius, node.radius),
                };
                min = (min.0.min(node.x - rx), min.1.min(node.y - ry));
                max = (max.0.max(node.x + rx), max.1.max(node.y + ry));
            }
        }
        if min.0 > max.0 || self.width <= 0.0 {
            return;
        }
        // Room for the cluster names above each blob and the edges.
        let (pad_x, pad_top, pad_bottom) = (36.0, 50.0, 30.0);
        let w = (max.0 - min.0).max(1.0);
        let h = (max.1 - min.1).max(1.0);
        let zoom = ((self.width - 2.0 * pad_x) / w)
            .min((self.height - pad_top - pad_bottom) / h)
            .clamp(MIN_ZOOM, if cluster.is_some() { 2.4 } else { 1.6 });
        let target = Camera {
            cx: (min.0 + max.0) * 0.5,
            cy: (min.1 + max.1) * 0.5 - (pad_top - pad_bottom) * 0.5 / zoom,
            zoom,
        };
        if animate {
            self.camera_target = Some(target);
        } else {
            self.camera = target;
            self.camera_target = None;
        }
    }

    /// Centre on one agent, close enough to read its neighbours.
    pub fn focus(&mut self, id: u64, animate: bool) {
        let Some(&i) = self.index.get(&id) else { return };
        let node = &self.sim.nodes[i];
        let target = Camera { cx: node.x, cy: node.y, zoom: self.camera.zoom.max(1.1).min(MAX_ZOOM) };
        self.follow = false;
        if animate {
            self.camera_target = Some(target);
        } else {
            self.camera = target;
            self.camera_target = None;
        }
    }

    /// The agent under a point (points), with a finger's slop.
    pub fn hit(&self, x: f32, y: f32, slop: f32) -> Option<u64> {
        let (wx, wy) = self.to_world(x, y);
        let mut best = None;
        let mut best_d = f32::MAX;
        for (slot, node) in self.slots.iter().zip(&self.sim.nodes) {
            if let Slot::Agent(id) = slot {
                let pad = slop / self.camera.zoom;
                let d = ((node.x - wx).powi(2) + (node.y - wy).powi(2)).sqrt();
                let inside = match self.style {
                    Style::Orbs => d < self.specs[id].radius + pad,
                    Style::Cards => {
                        let (hw, hh) = self.card_half(*id);
                        (node.x - wx).abs() < hw + pad && (node.y - wy).abs() < hh + pad
                    }
                };
                if inside && d < best_d {
                    best_d = d;
                    best = Some(*id);
                }
            }
        }
        best
    }

    /// d3's drag: pin while dragged, keep the simulation warm.
    pub fn drag_begin(&mut self, id: u64) -> bool {
        let Some(&i) = self.index.get(&id) else { return false };
        // The camera holds still under a dragging finger.
        self.follow = false;
        self.camera_target = None;
        self.drag = Some(i);
        let node = &mut self.sim.nodes[i];
        node.fx = Some(node.x);
        node.fy = Some(node.y);
        self.sim.set_alpha_target(0.3);
        true
    }

    pub fn drag_move(&mut self, x: f32, y: f32) {
        let (wx, wy) = self.to_world(x, y);
        if let Some(i) = self.drag {
            self.sim.nodes[i].fx = Some(wx);
            self.sim.nodes[i].fy = Some(wy);
        }
    }

    pub fn drag_end(&mut self) {
        if let Some(i) = self.drag.take() {
            self.sim.nodes[i].fx = None;
            self.sim.nodes[i].fy = None;
        }
        self.sim.set_alpha_target(0.0);
    }

    fn sim_running(&self) -> bool {
        self.sim.is_running() || self.sim.alpha_target() >= ALPHA_MIN
    }

    pub fn animating(&self) -> u32 {
        let mut bits = 0;
        let beams = self.beams.values().any(|&t| self.time - t < 1.2)
            || self.comets.iter().any(|c| self.time - c.2 < 1.5);
        let effects = !self.sparks.is_empty() || !self.bursts.is_empty();
        if self.sim_running() || self.camera_target.is_some() || self.drag.is_some() || beams || effects {
            bits |= ANIM_MOTION;
        }
        if self.specs.values().any(|s| s.flags & (FLAG_WORKING | FLAG_NEEDS_INPUT) != 0) {
            bits |= ANIM_AMBIENT;
        }
        if !self.burning().is_empty() || !self.embers.is_empty() {
            bits |= ANIM_FLAME;
        }
        bits
    }

    /// Advance to `now` (seconds): physics, camera easing.
    pub fn step(&mut self, now: f64) {
        let dt = self.last.map(|l| (now - l).clamp(0.0, 0.1) as f32).unwrap_or(0.0);
        self.last = Some(now);
        self.time += dt;
        // Bursts for state changes, at where those agents are now.
        self.sparks.scale = self.scale;
        for id in std::mem::take(&mut self.bursts) {
            let Some(&i) = self.index.get(&id) else { continue };
            let node = &self.sim.nodes[i];
            let (hw, hh) = self.half(&self.slots[i], node);
            let (x, y) = self.to_screen(node.x, node.y);
            let s = self.scale;
            let z = self.camera.zoom;
            let count = if self.style == Style::Cards { 44 } else { 28 };
            let pos = float2(x * s, y * s);
            let half = float2(hw * z * s, hh * z * s);
            self.sparks.emit_burst_around(pos, half, count);
        }
        self.sparks.update(dt);
        // Embers: a slow stream, a few a second per burning agent, taken
        // in turn so many flames do not cost more particles each.
        self.embers.scale = self.scale;
        let burning = self.burning();
        if burning.is_empty() {
            self.ember_accum = 0.0;
        } else {
            self.ember_accum += dt * 3.5 * burning.len().min(12) as f32;
            while self.ember_accum >= 1.0 {
                self.ember_accum -= 1.0;
                self.ember_turn = (self.ember_turn + 1) % burning.len();
                let i = burning[self.ember_turn];
                let c = self.flame_tint(i);
                self.embers.color = float4(c[0] * 2.6, c[1] * 2.6, c[2] * 2.6, 1.0);
                let (base, half_w, height) = self.flame_box(i);
                let start = float2(base.x, base.y - height * 0.45);
                self.embers.emit_ember(start, half_w * 0.45, 70.0 * self.camera.zoom.sqrt() * self.scale);
            }
        }
        self.embers.update(dt);
        let time = self.time;
        self.comets.retain(|c| time - c.2 < 1.5);
        if self.sim_running() {
            if !self.sim.is_running() {
                // alpha fell under alphaMin while a drag keeps the target up
                self.sim.set_alpha(ALPHA_MIN);
            }
            self.sim.update(dt);
        }
        if let Some(target) = self.camera_target {
            let k = 1.0 - (-dt * 9.0).exp();
            let c = &mut self.camera;
            c.cx += (target.cx - c.cx) * k;
            c.cy += (target.cy - c.cy) * k;
            c.zoom *= (target.zoom / c.zoom).powf(k);
            if (target.zoom / c.zoom - 1.0).abs() < 0.002
                && ((target.cx - c.cx).abs() + (target.cy - c.cy).abs()) * c.zoom < 0.5
            {
                *c = target;
                self.camera_target = None;
            }
        } else if self.follow && self.sim.is_running() {
            self.fit(None, false);
        }
    }

    pub fn node_points(&self) -> Vec<ScreenPoint> {
        self.slots
            .iter()
            .zip(&self.sim.nodes)
            .filter_map(|(slot, node)| {
                let Slot::Agent(id) = slot else { return None };
                let (x, y) = self.to_screen(node.x, node.y);
                let (hw, hh) = self.half(slot, node);
                let z = self.camera.zoom;
                Some(ScreenPoint {
                    id: *id,
                    x,
                    y,
                    radius: self.specs[id].radius * z,
                    count: 1,
                    half_w: hw * z,
                    half_h: hh * z,
                })
            })
            .collect()
    }

    /// Each cluster's centre and reach (points: the farthest disc's edge
    /// from the centre), for its name.
    pub fn cluster_points(&self) -> Vec<ScreenPoint> {
        let mut members: HashMap<u32, Vec<(f32, f32, f32)>> = HashMap::new();
        for (slot, node) in self.slots.iter().zip(&self.sim.nodes) {
            if let Slot::Agent(id) = slot {
                let spec = &self.specs[id];
                let (hw, hh) = self.half(slot, node);
                // A card's name goes above or below it: its height (and caption) counts.
                let reach = if self.style == Style::Cards { hh + 16.0 } else { hw.max(hh) };
                members.entry(spec.cluster).or_default().push((node.x, node.y, reach));
            }
        }
        let mut out: Vec<ScreenPoint> = members
            .into_iter()
            .map(|(c, list)| {
                let n = list.len() as f32;
                let cx = list.iter().map(|m| m.0).sum::<f32>() / n;
                let cy = list.iter().map(|m| m.1).sum::<f32>() / n;
                let reach = list
                    .iter()
                    .map(|m| ((m.0 - cx).powi(2) + (m.1 - cy).powi(2)).sqrt() + m.2)
                    .fold(0.0f32, f32::max);
                let (x, y) = self.to_screen(cx, cy);
                let r = reach * self.camera.zoom;
                ScreenPoint { id: c as u64, x, y, radius: r, count: list.len() as u32, half_w: r, half_h: r }
            })
            .collect();
        out.sort_by_key(|p| p.id);
        out
    }

    /// The renderer's input for this frame, in drawable pixels.
    pub fn scene(&self, scene: &mut Scene) {
        scene.blobs.clear();
        scene.edges.clear();
        scene.nodes.clear();
        scene.cards.clear();
        scene.sparks = self.sparks.to_segments();
        scene.sparks.extend(self.embers.to_segments());
        scene.flames.clear();
        for i in self.burning() {
            let Slot::Agent(id) = self.slots[i] else { continue };
            let (base, half_w, height) = self.flame_box(i);
            let spec = &self.specs[&id];
            let _ = spec;
            let tint = self.flame_tint(i);
            // Cards: roots start below the top edge, hidden behind the card.
            let depth = if self.style == Style::Cards { 0.30 } else { 0.3 };
            let intensity = if self.style == Style::Cards { 1.05 } else { 1.25 };
            let seed = (hash(id) % 1000) as f32 / 1000.0;
            let palette = if self.fire_palette { 1.0 } else { 0.0 };
            // A card burns along its top edge: three tongues of different
            // heights; a disc has one flame standing on it.
            let tongues: &[(f32, f32, f32)] = match self.style {
                // Narrow, taller than wide, spaced so they barely overlap
                // (additive stacking is what blew the earlier mound white).
                Style::Cards => &[
                    (-0.72, 0.20, 0.95),
                    (-0.36, 0.22, 1.35),
                    (0.0, 0.20, 1.05),
                    (0.36, 0.23, 1.55),
                    (0.72, 0.19, 0.85),
                ],
                Style::Orbs => &[(0.0, 1.0, 1.0)],
            };
            for (k, &(dx, w, hgt)) in tongues.iter().enumerate() {
                scene.flames.push(Flame {
                    pos: float2(base.x + dx * half_w, base.y),
                    size: float2(half_w * 2.0 * w, height * hgt),
                    tint: float4(tint[0], tint[1], tint[2], palette),
                    params: float4(seed + k as f32 * 0.31, intensity, depth, 0.0),
                });
            }
        }
        scene.time = self.time;
        scene.background = self.background;
        self.comet_edges(scene);
        if self.style == Style::Cards {
            self.scene_cards(scene);
            return;
        }
        let s = self.scale;
        let z = self.camera.zoom;
        let px = |x: f32, y: f32| {
            let (sx, sy) = self.to_screen(x, y);
            float2(sx * s, sy * s)
        };
        let margin = 80.0 * z.max(1.0) * s;
        let (w, h) = (self.width * s, self.height * s);
        let visible = |p: crate::math::Float2, r: f32| {
            p.x > -r - margin && p.y > -r - margin && p.x < w + r + margin && p.y < h + r + margin
        };

        for (slot, node) in self.slots.iter().zip(&self.sim.nodes) {
            match slot {
                Slot::Hub(c) => {
                    let color = self.clusters.get(c).map(|c| c.color).unwrap_or([0.5, 0.5, 0.6, 1.0]);
                    let n = self.counts.get(c).copied().unwrap_or(1);
                    let p = px(node.x, node.y);
                    let r = (self.link_distance(n) + 26.0) * z * s;
                    if visible(p, r) {
                        scene.blobs.push(Blob { pos: p, radius: r, weight: 1.0, color: float4(color[0], color[1], color[2], 1.0) });
                        scene.nodes.push(Node {
                            pos: p,
                            radius: (3.0 * z * s).max(1.5 * s),
                            phase: 0.0,
                            color: float4(color[0] * 0.55, color[1] * 0.55, color[2] * 0.55, 0.9),
                            flags: float4(0.0, 0.0, 0.0, 0.0),
                            ring: float4(0.0, 0.0, 0.0, 0.0),
                        });
                    }
                }
                Slot::Agent(id) => {
                    let spec = &self.specs[id];
                    let hub = &self.sim.nodes[self.hubs[&spec.cluster]];
                    let color = self.clusters.get(&spec.cluster).map(|c| c.color).unwrap_or([0.5, 0.5, 0.6, 1.0]);
                    let p = px(node.x, node.y);
                    let r = spec.radius * z * s;
                    let n = self.counts.get(&spec.cluster).copied().unwrap_or(1);
                    if visible(p, r * 3.0) {
                        let br = (self.link_distance(n) * 0.55 + 22.0) * z * s;
                        scene.blobs.push(Blob { pos: p, radius: br, weight: 0.9, color: float4(color[0], color[1], color[2], 1.0) });
                    }
                    let hp = px(hub.x, hub.y);
                    let ended = spec.flags & FLAG_ENDED != 0;
                    let c = spec.color;
                    let edge_alpha = if ended { 0.35 } else { 0.9 };
                    scene.edges.push(Edge {
                        start: hp,
                        end: p,
                        color: float4(c[0] * 0.8, c[1] * 0.8, c[2] * 0.8, edge_alpha),
                        width: (1.4 * z * s).clamp(0.8 * s, 4.0 * s),
                        anim_start: self.beams.get(id).copied().unwrap_or(-1.0),
                        _pad: [0.0; 2],
                    });
                    if !visible(p, r * 3.0) {
                        continue;
                    }
                    let f = spec.flags;
                    let on = |bit: u32| if f & bit != 0 { 1.0 } else { 0.0 };
                    scene.nodes.push(Node {
                        pos: p,
                        radius: r.max(1.5 * s),
                        phase: (hash(*id) % 1000) as f32 / 1000.0 * std::f32::consts::TAU,
                        color: float4(c[0], c[1], c[2], if ended { 0.45 } else { c[3] }),
                        flags: float4(on(FLAG_UNREAD), on(FLAG_NEEDS_INPUT), on(FLAG_WORKING), on(FLAG_HIGHLIGHT)),
                        ring: float4(0.04, 0.77, 0.9, 1.0),
                    });
                }
            }
        }
    }

    /// Slots of working agents on screen (not ended): the ones that burn.
    fn burning(&self) -> Vec<usize> {
        let s = self.scale;
        let (w, h) = (self.width * s, self.height * s);
        self.slots
            .iter()
            .enumerate()
            .filter_map(|(i, slot)| {
                let Slot::Agent(id) = slot else { return None };
                let spec = self.specs.get(id)?;
                if spec.flags & FLAG_WORKING == 0 || spec.flags & FLAG_ENDED != 0 {
                    return None;
                }
                let (base, half_w, height) = self.flame_box(i);
                let inside = base.x + half_w > 0.0 && base.x - half_w < w && base.y > 0.0 && base.y - height < h;
                inside.then_some(i)
            })
            .collect()
    }

    /// A flame's colour: the reference fire's orange in the fire palette,
    /// else the status colour (Cards: its status line's #55b6d4).
    fn flame_tint(&self, i: usize) -> [f32; 3] {
        if self.fire_palette {
            return [1.0, 0.55, 0.05];
        }
        match (self.style, &self.slots[i]) {
            (Style::Cards, _) => [0x55 as f32 / 255.0, 0xb6 as f32 / 255.0, 0xd4 as f32 / 255.0],
            (_, Slot::Agent(id)) => self.specs.get(id).map(|s| [s.color[0], s.color[1], s.color[2]]).unwrap_or([1.0, 0.55, 0.05]),
            _ => [1.0, 0.55, 0.05],
        }
    }

    /// A slot's flame in drawable pixels: base point, half width, height.
    /// Orbs: standing on the disc's centre (the disc covers its root).
    /// Cards: rising from the card's top edge (the card covers its root).
    fn flame_box(&self, i: usize) -> (crate::math::Float2, f32, f32) {
        let node = &self.sim.nodes[i];
        let s = self.scale;
        let z = self.camera.zoom;
        let (x, y) = self.to_screen(node.x, node.y);
        match (self.style, &self.slots[i]) {
            (Style::Cards, Slot::Agent(id)) => {
                let (hw, hh) = self.card_half(*id);
                (float2(x * s, (y - hh * z + 6.0 * z) * s), hw * z * s, (hh * 2.0 * 1.25) * z * s)
            }
            (_, Slot::Agent(id)) => {
                let r = self.specs.get(id).map(|sp| sp.radius).unwrap_or(8.0);
                (float2(x * s, y * s), r * 1.7 * z * s, r * 5.2 * z * s)
            }
            _ => (float2(x * s, y * s), 0.0, 0.0),
        }
    }

    /// Comets: a beam along a straight edge between two agents.
    fn comet_edges(&self, scene: &mut Scene) {
        let s = self.scale;
        for &(from, to, start) in &self.comets {
            let (Some(&a), Some(&b)) = (self.index.get(&from), self.index.get(&to)) else { continue };
            let (na, nb) = (&self.sim.nodes[a], &self.sim.nodes[b]);
            let (ax, ay) = self.to_screen(na.x, na.y);
            let (bx, by) = self.to_screen(nb.x, nb.y);
            scene.edges.push(Edge {
                start: float2(ax * s, ay * s),
                end: float2(bx * s, by * s),
                color: float4(0.3, 0.3, 0.36, 0.0),
                width: 1.5 * s,
                anim_start: start,
                _pad: [0.0; 2],
            });
        }
    }

    /// How far the cards' text has faded at this zoom: 0 = readable (the
    /// app draws it), 1 = too small, the card tinted by its state instead.
    pub fn pill_amount(&self) -> f32 {
        // The 16-unit font is legible from about 7 pt on screen.
        let font = 16.0 * CARD_SCALE * self.camera.zoom;
        ((7.5 - font) / 1.5).clamp(0.0, 1.0)
    }

    /// The Cards style: the original's blocks (values in the table at the
    /// top). Edges centre to centre under opaque cards, so they meet the
    /// borders; text is the app's overlay.
    fn scene_cards(&self, scene: &mut Scene) {
        scene.background = CARD_BACKGROUND;
        let s = self.scale;
        let z = self.camera.zoom;
        let px = |x: f32, y: f32| {
            let (sx, sy) = self.to_screen(x, y);
            float2(sx * s, sy * s)
        };
        let (w, h) = (self.width * s, self.height * s);
        let pill = self.pill_amount();
        let mix = |a: f32, b: f32, t: f32| a + (b - a) * t;
        let e = CARD_EDGE_COLOR;
        let edge_w = (CARD_EDGE * z * s).max(1.0 * s);

        for (slot, node) in self.slots.iter().zip(&self.sim.nodes) {
            let Slot::Agent(id) = slot else { continue };
            let spec = &self.specs[id];
            let hub = &self.sim.nodes[self.hubs[&spec.cluster]];
            let fade = if spec.flags & FLAG_ENDED != 0 { 0.5 } else { 1.0 };
            scene.edges.push(Edge {
                start: px(hub.x, hub.y),
                end: px(node.x, node.y),
                color: float4(e[0], e[1], e[2], fade),
                width: edge_w,
                anim_start: self.beams.get(id).copied().unwrap_or(-1.0),
                _pad: [0.0; 2],
            });
        }
        for (slot, node) in self.slots.iter().zip(&self.sim.nodes) {
            let Slot::Agent(id) = slot else { continue };
            let spec = &self.specs[id];
            let (hw, hh) = self.card_half(*id);
            let (cw, ch) = (hw * 2.0 * z * s, hh * 2.0 * z * s);
            let p = px(node.x, node.y);
            if p.x < -cw || p.y < -ch * 2.0 || p.x > w + cw || p.y > h + ch * 2.0 {
                continue;
            }
            let c = spec.color;
            let f = spec.flags;
            // Too small to read: the fill takes the state's colour.
            let t = pill * 0.55;
            let fill = float4(mix(CARD_FILL[0], c[0], t), mix(CARD_FILL[1], c[1], t), mix(CARD_FILL[2], c[2], t), 1.0);
            // The original's border; brighter (same hue) for unread, near-white
            // for the agent the graph was entered from.
            let line = if f & FLAG_HIGHLIGHT != 0 {
                [0.80, 0.82, 0.95]
            } else if f & FLAG_UNREAD != 0 {
                [0.50, 0.50, 0.72]
            } else {
                CARD_LINE
            };
            scene.cards.push(Card {
                pos: p,
                size: float2(cw, ch),
                color: fill,
                corner_radius: CARD_CORNER * z * s,
                scale: 1.0,
                border: float4(line[0], line[1], line[2], 1.0),
                border_width: (CARD_BORDER * z * s).max(0.75 * s),
                _pad: [0.0; 3],
            });
        }
    }
}
