//! The simulation against hand-computed d3 ticks, and the graph's promises
//! (positions kept across updates, clusters apart). `cargo test`.

use graphcore::force_graph::{Anchor, ForceGraph, ForceLink, ForceNode};
use graphcore::graph::{ClusterSpec, Graph, NodeSpec};

/// One force at a time: the others off.
fn bare() -> ForceGraph {
    let mut g = ForceGraph::new();
    g.many_body = None;
    g.center = None;
    g.collision = None;
    g
}

fn close(a: f32, b: f32) -> bool {
    (a - b).abs() < 1e-4
}

// Every first tick: alpha = 1 + (0 - 1) * 0.02276277904418933 = 0.97723722.
const A1: f32 = 1.0 - 0.02276277904418933;

#[test]
fn many_body_first_tick() {
    let mut g = bare();
    g.many_body = Some(graphcore::force_graph::ManyBodyConfig { strength: -30.0, ..Default::default() });
    g.add_node(ForceNode::new(0.0, 0.0));
    g.add_node(ForceNode::new(10.0, 0.0));
    g.tick();
    // w = -30 * a / 100; v0 = 10 * w; x0 = v0 * 0.6
    let x0 = 10.0 * (-30.0 * A1 / 100.0) * 0.6;
    assert!(close(g.nodes[0].x, x0), "{} vs {}", g.nodes[0].x, x0);
    assert!(close(g.nodes[1].x, 10.0 - x0));
    assert!(close(x0, -1.7590270));
}

#[test]
fn many_body_per_node_strength_is_d3s() {
    // Each node feels the other's strength: node 0 is pushed by node 1's.
    let mut g = bare();
    g.many_body = Some(Default::default());
    let mut a = ForceNode::new(0.0, 0.0);
    a.strength = Some(-10.0);
    let mut b = ForceNode::new(10.0, 0.0);
    b.strength = Some(-100.0);
    g.add_node(a);
    g.add_node(b);
    g.tick();
    assert!(close(g.nodes[0].x, 10.0 * (-100.0 * A1 / 100.0) * 0.6));
    assert!(close(g.nodes[1].x, 10.0 - 10.0 * (-10.0 * A1 / 100.0) * 0.6));
}

#[test]
fn link_first_tick() {
    let mut g = bare();
    g.add_node(ForceNode::new(0.0, 0.0));
    g.add_node(ForceNode::new(100.0, 0.0));
    g.add_link(ForceLink::new(0, 1).with_distance(30.0).with_strength(1.0));
    g.tick();
    // l = (100 - 30) / 100 * a; each end moves half of 100 * l, times 0.6
    let v = 100.0 * (70.0 / 100.0 * A1) * 0.5 * 0.6;
    assert!(close(g.nodes[0].x, v), "{}", g.nodes[0].x);
    assert!(close(g.nodes[1].x, 100.0 - v));
    assert!(close(v, 20.521982));
}

#[test]
fn collide_first_tick() {
    let mut g = bare();
    g.collision = Some(Default::default());
    g.add_node(ForceNode::new(0.0, 0.0).with_radius(10.0));
    g.add_node(ForceNode::new(5.0, 0.0).with_radius(10.0));
    g.tick();
    // overlap (20 - 5) / 5 = 3; move 15, half each; times 0.6
    assert!(close(g.nodes[0].x, -4.5));
    assert!(close(g.nodes[1].x, 9.5));
}

#[test]
fn center_moves_positions() {
    let mut g = bare();
    g.center = Some(Default::default());
    g.add_node(ForceNode::new(10.0, 4.0));
    g.add_node(ForceNode::new(20.0, -4.0));
    g.tick();
    assert!(close(g.nodes[0].x, -5.0) && close(g.nodes[1].x, 5.0));
    assert!(close(g.nodes[0].y, 4.0));
}

#[test]
fn anchor_is_force_x() {
    let mut g = bare();
    let mut n = ForceNode::new(0.0, 0.0);
    n.anchor = Some(Anchor { node: None, x: 10.0, y: -10.0, strength: 0.1, strength_y: None });
    g.add_node(n);
    g.tick();
    // vx = (10 - 0) * 0.1 * a, x = vx * 0.6
    assert!(close(g.nodes[0].x, 10.0 * 0.1 * A1 * 0.6));
    assert!(close(g.nodes[0].y, -10.0 * 0.1 * A1 * 0.6));
}

#[test]
fn anchor_to_node_and_pinning() {
    let mut g = bare();
    let mut hub = ForceNode::new(50.0, 0.0);
    hub.pin();
    g.add_node(hub);
    let mut n = ForceNode::new(0.0, 0.0);
    n.anchor = Some(Anchor { node: Some(0), x: 0.0, y: 0.0, strength: 0.1, strength_y: None });
    g.add_node(n);
    for _ in 0..400 {
        g.tick();
    }
    assert_eq!(g.nodes[0].x, 50.0);
    assert!((g.nodes[1].x - 50.0).abs() < 5.0, "{}", g.nodes[1].x);
}

#[test]
fn alpha_cools_after_about_300_ticks() {
    let mut g = bare();
    g.add_node(ForceNode::new(0.0, 0.0));
    let mut ticks = 0;
    while g.is_running() {
        g.tick();
        ticks += 1;
    }
    assert_eq!(ticks, 300);
}

fn spec(id: u64, cluster: u32) -> NodeSpec {
    NodeSpec { id, cluster, color: [1.0; 4], radius: 8.0, flags: 0, size: [0.0; 2] }
}

fn clusters(n: u32) -> Vec<ClusterSpec> {
    (1..=n).map(|id| ClusterSpec { id, color: [1.0; 4] }).collect()
}

#[test]
fn update_keeps_positions_and_reheats_gently() {
    let mut g = Graph::new();
    g.resize(400.0, 800.0, 3.0);
    let nodes: Vec<NodeSpec> = (1..=12).map(|i| spec(i, (i % 3 + 1) as u32)).collect();
    g.set_nodes(&clusters(3), &nodes);
    for _ in 0..600 {
        g.sim.tick();
    }
    let before: Vec<_> = g.node_points();
    let camera = g.camera;

    // One more agent: nobody else moves at once, alpha only warms.
    let mut more = nodes.clone();
    more.push(spec(13, 2));
    g.set_nodes(&clusters(3), &more);
    assert!(g.sim.alpha() <= 0.31 && g.sim.alpha() >= 0.29);
    g.camera = camera;
    for p in &before {
        let q = g.node_points().into_iter().find(|q| q.id == p.id).unwrap();
        assert!((p.x - q.x).abs() < 1e-3 && (p.y - q.y).abs() < 1e-3);
    }

    // Same list again (a state change only): no reheat.
    g.sim.set_alpha(0.0);
    let mut restyled = more.clone();
    restyled[0].flags = 4;
    g.set_nodes(&clusters(3), &restyled);
    assert_eq!(g.sim.alpha(), 0.0);

    // One fewer: the rest stay put.
    let fewer: Vec<_> = more.iter().copied().filter(|n| n.id != 5).collect();
    let kept: Vec<_> = g.node_points();
    g.set_nodes(&clusters(3), &fewer);
    for q in g.node_points() {
        let p = kept.iter().find(|p| p.id == q.id).unwrap();
        assert!((p.x - q.x).abs() < 1e-3);
    }
}

#[test]
fn clusters_separate() {
    let mut g = Graph::new();
    g.resize(400.0, 800.0, 3.0);
    let nodes: Vec<NodeSpec> = (1..=40).map(|i| spec(i, (i % 5 + 1) as u32)).collect();
    g.set_nodes(&clusters(5), &nodes);
    for _ in 0..600 {
        g.sim.tick();
    }
    let points = g.node_points();
    let pos = |id: u64| points.iter().find(|p| p.id == id).map(|p| (p.x, p.y)).unwrap();
    let dist = |a: (f32, f32), b: (f32, f32)| ((a.0 - b.0).powi(2) + (a.1 - b.1).powi(2)).sqrt();
    let (mut inside, mut ni, mut across, mut na) = (0.0, 0, 0.0, 0);
    for a in &nodes {
        for b in &nodes {
            if a.id < b.id {
                let d = dist(pos(a.id), pos(b.id));
                if a.cluster == b.cluster { inside += d; ni += 1 } else { across += d; na += 1 }
            }
        }
    }
    let (inside, across) = (inside / ni as f32, across / na as f32);
    assert!(across > inside * 2.0, "inside {inside} across {across}");
}

#[test]
fn drag_pins_and_releases() {
    let mut g = Graph::new();
    g.resize(400.0, 800.0, 2.0);
    let nodes: Vec<NodeSpec> = (1..=6).map(|i| spec(i, 1)).collect();
    g.set_nodes(&clusters(1), &nodes);
    let p = g.node_points()[0];
    assert_eq!(g.hit(p.x + 3.0, p.y, 4.0), Some(p.id));
    assert!(g.drag_begin(p.id));
    g.drag_move(100.0, 100.0);
    for i in 0..30 {
        g.step(i as f64 / 120.0);
    }
    let q = g.node_points().into_iter().find(|q| q.id == p.id).unwrap();
    assert!((q.x - 100.0).abs() < 0.5 && (q.y - 100.0).abs() < 0.5, "{q:?}");
    assert!(g.sim.alpha() > 0.05);
    g.drag_end();
    assert_eq!(g.sim.alpha_target(), 0.0);
}

#[test]
fn zoom_keeps_the_point_under_the_fingers() {
    let mut g = Graph::new();
    g.resize(400.0, 800.0, 2.0);
    g.set_nodes(&clusters(1), &[spec(1, 1)]);
    let before = g.to_world(120.0, 300.0);
    g.zoom_at(1.7, 120.0, 300.0);
    let after = g.to_world(120.0, 300.0);
    assert!((before.0 - after.0).abs() < 1e-3 && (before.1 - after.1).abs() < 1e-3);
}

#[test]
fn boxes_push_apart_along_the_short_axis() {
    let mut g = bare();
    g.collision = Some(Default::default());
    let mut a = ForceNode::new(0.0, 0.0);
    a.half = Some((50.0, 10.0));
    let mut b = ForceNode::new(30.0, 5.0);
    b.half = Some((50.0, 10.0));
    g.add_node(a);
    g.add_node(b);
    for _ in 0..60 {
        g.tick();
    }
    let (a, b) = (&g.nodes[0], &g.nodes[1]);
    // Overlap was 70 across, 15 down: they part vertically, not sideways.
    assert!((b.y - a.y).abs() >= 19.0, "dy {}", (b.y - a.y).abs());
    assert!((b.x - a.x).abs() < 40.0, "dx {}", (b.x - a.x).abs());
}

#[test]
fn cards_do_not_overlap_at_forty() {
    use graphcore::graph::{CARD_H, CARD_W, Style};
    let mut g = Graph::new();
    g.resize(402.0, 800.0, 3.0);
    g.set_style(Style::Cards);
    let nodes: Vec<NodeSpec> = (1..=40).map(|i| spec(i, (i % 6 + 1) as u32)).collect();
    g.set_nodes(&clusters(6), &nodes);
    for _ in 0..600 {
        g.sim.tick();
    }
    let z = g.camera.zoom;
    let points = g.node_points();
    let mut worst: f32 = 0.0;
    for (i, a) in points.iter().enumerate() {
        assert!((a.half_w - CARD_W * 0.5 * z).abs() < 1e-3);
        for b in &points[i + 1..] {
            let ox = CARD_W * z - (a.x - b.x).abs();
            let oy = CARD_H * z - (a.y - b.y).abs();
            if ox > 0.0 && oy > 0.0 {
                worst = worst.max(ox.min(oy) / z);
            }
        }
    }
    assert!(worst < 2.0, "cards overlap by {worst} world units");
}

#[test]
fn style_switch_keeps_agents_and_reheats() {
    use graphcore::graph::Style;
    let mut g = Graph::new();
    g.resize(400.0, 800.0, 3.0);
    let nodes: Vec<NodeSpec> = (1..=12).map(|i| spec(i, (i % 3 + 1) as u32)).collect();
    g.set_nodes(&clusters(3), &nodes);
    for _ in 0..400 {
        g.sim.tick();
    }
    let orbs = g.node_points();
    g.set_style(Style::Cards);
    assert!(g.sim.alpha() >= 0.5);
    let cards = g.node_points();
    assert_eq!(orbs.len(), cards.len());
    assert!(cards[0].half_w > orbs[0].half_w * 3.0);
    g.set_style(Style::Orbs);
    assert_eq!(g.node_points().len(), 12);
}
