//! The C ABI the app calls (include/graphcore.h). Everything runs on the
//! thread that owns the view (the main thread); the handle is not shared.

use core::ffi::c_void;

use crate::graph::{Camera, ClusterSpec, Graph, NodeSpec, ScreenPoint};
use crate::render::{Renderer, Scene};

pub struct GcGraph {
    graph: Graph,
    renderer: Renderer,
    scene: Scene,
}

#[repr(C)]
pub struct GcNode {
    pub id: u64,
    pub cluster: u32,
    pub flags: u32,
    pub color: [f32; 4],
    pub radius: f32,
    /// Cards style: the card's size from its text, world units (0: default).
    pub width: f32,
    pub height: f32,
}

#[repr(C)]
pub struct GcCluster {
    pub id: u32,
    pub color: [f32; 4],
}

#[repr(C)]
pub struct GcCamera {
    pub cx: f32,
    pub cy: f32,
    pub zoom: f32,
}

unsafe fn slice<'a, T>(ptr: *const T, len: usize) -> &'a [T] {
    if ptr.is_null() || len == 0 { &[] } else { unsafe { std::slice::from_raw_parts(ptr, len) } }
}

/// `device` is an MTLDevice (unretained; the app keeps it alive).
#[unsafe(no_mangle)]
pub extern "C" fn gc_create(device: *const c_void) -> *mut GcGraph {
    Box::into_raw(Box::new(GcGraph { graph: Graph::new(), renderer: Renderer::new(device), scene: Scene::default() }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_destroy(g: *mut GcGraph) {
    if !g.is_null() {
        drop(unsafe { Box::from_raw(g) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_set_background(g: &mut GcGraph, r: f32, gr: f32, b: f32) {
    g.graph.background = [r, gr, b, 1.0];
}

/// Full replace; ids seen before keep their positions.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_set_nodes(
    g: &mut GcGraph,
    clusters: *const GcCluster,
    cluster_count: usize,
    nodes: *const GcNode,
    node_count: usize,
) {
    let clusters: Vec<ClusterSpec> =
        unsafe { slice(clusters, cluster_count) }.iter().map(|c| ClusterSpec { id: c.id, color: c.color }).collect();
    let nodes: Vec<NodeSpec> = unsafe { slice(nodes, node_count) }
        .iter()
        .map(|n| NodeSpec { id: n.id, cluster: n.cluster, color: n.color, radius: n.radius, flags: n.flags, size: [n.width, n.height] })
        .collect();
    g.graph.set_nodes(&clusters, &nodes);
}

/// The view's size in points and its pixels per point.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_resize(g: &mut GcGraph, width: f32, height: f32, scale: f32) {
    g.graph.resize(width, height, scale);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_get_camera(g: &GcGraph) -> GcCamera {
    let c = g.graph.camera;
    GcCamera { cx: c.cx, cy: c.cy, zoom: c.zoom }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_set_camera(g: &mut GcGraph, camera: GcCamera) {
    g.graph.set_camera(Camera { cx: camera.cx, cy: camera.cy, zoom: camera.zoom });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_pan(g: &mut GcGraph, dx: f32, dy: f32) {
    g.graph.pan(dx, dy);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_zoom_at(g: &mut GcGraph, factor: f32, x: f32, y: f32) {
    g.graph.zoom_at(factor, x, y);
}

/// Frame one cluster (`cluster` >= 0) or everything (-1).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_fit(g: &mut GcGraph, cluster: i64, animate: bool) {
    g.graph.fit(if cluster < 0 { None } else { Some(cluster as u32) }, animate);
}

/// Advance to `now` (seconds) and draw into `drawable` (a CAMetalDrawable
/// of `width` x `height` pixels), which sokol presents. Returns what still
/// moves: bit 0 motion (draw every frame), bit 1 ambient (pulses only).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_frame(g: &mut GcGraph, now: f64, drawable: *const c_void, width: i32, height: i32) -> u32 {
    g.graph.step(now);
    g.graph.scene(&mut g.scene);
    g.renderer.render(&mut g.scene, drawable, width, height);
    g.graph.animating()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_animating(g: &GcGraph) -> u32 {
    g.graph.animating()
}

/// The agent under a point (points); false if none.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_hit(g: &GcGraph, x: f32, y: f32, slop: f32, id: &mut u64) -> bool {
    match g.graph.hit(x, y, slop) {
        Some(found) => {
            *id = found;
            true
        }
        None => false,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_drag_begin(g: &mut GcGraph, id: u64) -> bool {
    g.graph.drag_begin(id)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_drag_move(g: &mut GcGraph, x: f32, y: f32) {
    g.graph.drag_move(x, y);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_drag_end(g: &mut GcGraph) {
    g.graph.drag_end();
}

fn copy_out(points: Vec<ScreenPoint>, out: *mut ScreenPoint, cap: usize) -> usize {
    let n = points.len().min(cap);
    if !out.is_null() {
        unsafe { std::ptr::copy_nonoverlapping(points.as_ptr(), out, n) };
    }
    points.len()
}

/// Every agent's screen position (points). Returns the total count; writes
/// at most `cap`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_node_points(g: &GcGraph, out: *mut ScreenPoint, cap: usize) -> usize {
    copy_out(g.graph.node_points(), out, cap)
}

/// Every cluster's centre and reach (points); `count` is its agents.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_cluster_points(g: &GcGraph, out: *mut ScreenPoint, cap: usize) -> usize {
    copy_out(g.graph.cluster_points(), out, cap)
}

/// Centre the camera on one agent (and keep it there: no more following).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_focus(g: &mut GcGraph, id: u64, animate: bool) {
    g.graph.focus(id, animate);
}

/// 0 = Orbs (discs in blobs), 1 = Cards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_set_style(g: &mut GcGraph, style: u32) {
    g.graph.set_style(if style == 1 { crate::graph::Style::Cards } else { crate::graph::Style::Orbs });
}

/// How far cards have shrunk to pills at this zoom (0 card, 1 pill).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_pill_amount(g: &GcGraph) -> f32 {
    g.graph.pill_amount()
}

/// Flames in the reference fire palette (true) or the status colour.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_set_fire_palette(g: &mut GcGraph, fire: bool) {
    g.graph.fire_palette = fire;
}

/// Hook: a packet along the edge from one agent to another (a mailbox
/// message, later). Nothing calls it yet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gc_comet(g: &mut GcGraph, from: u64, to: u64) {
    g.graph.comet(from, to);
}
