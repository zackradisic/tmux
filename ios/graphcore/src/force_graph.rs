//! Force-directed graph simulation using velocity Verlet integration
//!
//! Uses a fixed timestep accumulator for stable physics (from cloth.rs pattern)
//! and velocity Verlet integration with alpha decay (from d3-force).
//!
//! graphcore: copied from ~/Code/optimizing-compilers/src/force_graph.rs.
//! Additions, each marked `graphcore:`: a per-node many-body strength (d3's
//! `manyBody.strength(fn)`), forceX/forceY toward an anchor (a fixed point
//! or another node, d3-force/src/x.js and y.js), a per-graph timestep,
//! links replaced in place, alpha set from outside.

use std::time::{SystemTime, UNIX_EPOCH};

/// Fixed physics timestep (120 Hz)
// pub const TIME_STEP: f32 = 1.0 / 120.0;
pub const TIME_STEP: f32 = 1.0 / 60.0;

/// Default velocity decay (damping) per step
pub const VELOCITY_DECAY: f32 = 0.6;

/// Default alpha decay rate: 1 - pow(0.001, 1/300)
/// This means alpha decays to 0.001 after ~300 iterations
pub const ALPHA_DECAY: f32 = 0.02276277904418933;

/// Minimum alpha before simulation stops
pub const ALPHA_MIN: f32 = 0.001;

/// Initial alpha value
pub const ALPHA_INITIAL: f32 = 1.0;

/// Small jitter to break symmetry
const JIGGLE: f32 = 1e-6;

fn time_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs_f64()
}

/// A node in the force-directed graph
#[derive(Clone, Debug)]
pub struct ForceNode {
    /// Current position
    pub x: f32,
    pub y: f32,
    /// Velocity
    pub vx: f32,
    pub vy: f32,
    /// Fixed position (if Some, node is pinned)
    pub fx: Option<f32>,
    pub fy: Option<f32>,
    /// Node index (set by simulation)
    pub index: usize,
    /// Optional radius for collision detection
    pub radius: f32,
    /// graphcore: this node's many-body strength (None: the config's)
    pub strength: Option<f32>,
    /// graphcore: forceX/forceY toward an anchor
    pub anchor: Option<Anchor>,
    /// graphcore: collide as a box with these half extents (a card); a
    /// node without one is a box of its radius when it meets a card.
    pub half: Option<(f32, f32)>,
}

/// graphcore: d3's forceX + forceY for one node: each tick
/// `vx += (target_x - x) * strength * alpha`, same for y. The target is a
/// fixed point, or another node's current position (a cluster's hub).
#[derive(Clone, Copy, Debug)]
pub struct Anchor {
    pub node: Option<usize>,
    pub x: f32,
    pub y: f32,
    pub strength: f32,
    /// forceY's strength when it differs from forceX's
    pub strength_y: Option<f32>,
}

impl Default for ForceNode {
    fn default() -> Self {
        Self {
            x: 0.0,
            y: 0.0,
            vx: 0.0,
            vy: 0.0,
            fx: None,
            fy: None,
            index: 0,
            radius: 10.0,
            strength: None,
            anchor: None,
            half: None,
        }
    }
}

impl ForceNode {
    pub fn new(x: f32, y: f32) -> Self {
        Self {
            x,
            y,
            ..Default::default()
        }
    }

    pub fn with_radius(mut self, radius: f32) -> Self {
        self.radius = radius;
        self
    }

    /// Pin the node at its current position
    pub fn pin(&mut self) {
        self.fx = Some(self.x);
        self.fy = Some(self.y);
    }

    /// Unpin the node
    pub fn unpin(&mut self) {
        self.fx = None;
        self.fy = None;
    }

    /// Check if node is pinned
    pub fn is_pinned(&self) -> bool {
        self.fx.is_some() || self.fy.is_some()
    }
}

/// A link (edge) between two nodes
#[derive(Clone, Debug)]
pub struct ForceLink {
    /// Source node index
    pub source: usize,
    /// Target node index
    pub target: usize,
    /// Desired distance
    pub distance: f32,
    /// Link strength (0.0 to 1.0)
    pub strength: f32,
}

impl ForceLink {
    pub fn new(source: usize, target: usize) -> Self {
        Self {
            source,
            target,
            distance: 150.0, // Match d3-force default
            strength: 1.0,
        }
    }

    pub fn with_distance(mut self, distance: f32) -> Self {
        self.distance = distance;
        self
    }

    pub fn with_strength(mut self, strength: f32) -> Self {
        self.strength = strength;
        self
    }
}

/// Configuration for the many-body (repulsion) force
#[derive(Clone, Debug)]
pub struct ManyBodyConfig {
    /// Strength of the force (negative = repulsion, positive = attraction)
    /// Default: -30.0
    pub strength: f32,
    /// Minimum distance to prevent extreme forces
    pub distance_min: f32,
    /// Maximum distance beyond which force is zero
    pub distance_max: f32,
}

impl Default for ManyBodyConfig {
    fn default() -> Self {
        Self {
            strength: -800.0, // Match d3-force default
            distance_min: 1.0,
            distance_max: f32::INFINITY,
        }
    }
}

/// Configuration for the link (spring) force
#[derive(Clone, Debug)]
pub struct LinkConfig {
    /// Number of constraint iterations per step
    pub iterations: usize,
}

impl Default for LinkConfig {
    fn default() -> Self {
        Self { iterations: 1 }
    }
}

/// Configuration for the centering force
#[derive(Clone, Debug)]
pub struct CenterConfig {
    /// Target center X
    pub x: f32,
    /// Target center Y
    pub y: f32,
    /// Strength of centering (0.0 to 1.0)
    pub strength: f32,
}

impl Default for CenterConfig {
    fn default() -> Self {
        Self {
            x: 0.0,
            y: 0.0,
            strength: 1.0,
        }
    }
}

/// Configuration for the collision force
#[derive(Clone, Debug)]
pub struct CollisionConfig {
    /// Collision radius for each node (default: 60.0 to match d3)
    pub radius: f32,
    /// Strength of collision response (0.0 to 1.0)
    pub strength: f32,
    /// Number of iterations per step
    pub iterations: usize,
}

impl Default for CollisionConfig {
    fn default() -> Self {
        Self {
            radius: 60.0, // Match d3-force: d3.forceCollide().radius(60)
            strength: 1.0,
            iterations: 1,
        }
    }
}

/// Simple LCG random number generator (matches d3-force)
struct Lcg {
    state: u32,
}

impl Lcg {
    const A: u32 = 1664525;
    const C: u32 = 1013904223;

    fn new(seed: u32) -> Self {
        Self { state: seed }
    }

    fn next(&mut self) -> f32 {
        self.state = self.state.wrapping_mul(Self::A).wrapping_add(Self::C);
        (self.state as f32) / (u32::MAX as f32)
    }

    /// Random value in range [-0.5, 0.5] * scale
    fn jiggle(&mut self) -> f32 {
        (self.next() - 0.5) * JIGGLE
    }
}

/// Force-directed graph simulation
pub struct ForceGraph {
    /// Nodes in the simulation
    pub nodes: Vec<ForceNode>,
    /// Links between nodes
    pub links: Vec<ForceLink>,

    // Simulation state
    /// Current alpha (simulation "temperature")
    alpha: f32,
    /// Target alpha
    alpha_target: f32,
    /// Alpha decay rate
    alpha_decay: f32,
    /// Velocity decay (damping)
    velocity_decay: f32,

    // Fixed timestep accumulator
    accumulator: f32,
    current_time: f64,

    // Force configurations
    pub many_body: Option<ManyBodyConfig>,
    pub link_config: LinkConfig,
    pub center: Option<CenterConfig>,
    pub collision: Option<CollisionConfig>,

    // Random number generator
    rng: Lcg,

    // Cached data for link force
    /// Degree count for each node (number of connected links)
    degrees: Vec<usize>,

    /// graphcore: seconds per tick (TIME_STEP by default)
    pub time_step: f32,
}

impl ForceGraph {
    pub fn new() -> Self {
        Self {
            nodes: Vec::new(),
            links: Vec::new(),
            alpha: ALPHA_INITIAL,
            alpha_target: 0.0,
            alpha_decay: ALPHA_DECAY,
            velocity_decay: VELOCITY_DECAY,
            accumulator: 0.0,
            current_time: time_secs(),
            many_body: Some(ManyBodyConfig::default()),
            link_config: LinkConfig::default(),
            center: Some({
                let mut c = CenterConfig::default();
                // c.strength = 0.001;
                c.strength = 1.0;
                c
            }),
            collision: Some(CollisionConfig::default()),
            rng: Lcg::new(42),
            degrees: Vec::new(),
            time_step: TIME_STEP,
        }
    }

    /// Set the center target position
    pub fn set_center(&mut self, x: f32, y: f32) {
        if let Some(ref mut center) = self.center {
            center.x = x;
            center.y = y;
        } else {
            self.center = Some(CenterConfig {
                x,
                y,
                ..Default::default()
            });
        }
    }

    /// Add a node and return its index
    pub fn add_node(&mut self, mut node: ForceNode) -> usize {
        let index = self.nodes.len();
        node.index = index;
        self.nodes.push(node);
        self.degrees.push(0);
        index
    }

    /// Add a link between two nodes
    pub fn add_link(&mut self, link: ForceLink) {
        if link.source < self.nodes.len() && link.target < self.nodes.len() {
            self.degrees[link.source] += 1;
            self.degrees[link.target] += 1;
            self.links.push(link);
        }
    }

    /// Initialize nodes in a phyllotaxis spiral pattern (golden angle)
    /// Good starting positions for force-directed layout
    pub fn initialize_positions(&mut self) {
        let golden_angle = std::f32::consts::PI * (3.0 - 5.0_f32.sqrt());
        for (i, node) in self.nodes.iter_mut().enumerate() {
            if node.fx.is_none() && node.fy.is_none() {
                let radius = 10.0 * (0.5 + i as f32).sqrt();
                let angle = i as f32 * golden_angle;
                node.x = radius * angle.cos();
                node.y = radius * angle.sin();
            }
        }
    }

    /// Restart the simulation (reset alpha to initial value)
    pub fn restart(&mut self) {
        self.alpha = ALPHA_INITIAL;
    }

    /// Stop the simulation
    pub fn stop(&mut self) {
        self.alpha = 0.0;
    }

    /// Check if simulation is running
    pub fn is_running(&self) -> bool {
        self.alpha >= ALPHA_MIN
    }

    /// Get current alpha value
    pub fn alpha(&self) -> f32 {
        self.alpha
    }

    /// Set alpha target (simulation will converge toward this)
    pub fn set_alpha_target(&mut self, target: f32) {
        self.alpha_target = target;
    }

    /// Update simulation with real elapsed time
    /// Uses fixed timestep accumulator for stability
    pub fn update(&mut self, dt: f32) {
        if !self.is_running() {
            return;
        }

        let frame_time = dt;
        self.accumulator += frame_time;

        // graphcore: a stall (app in the background) must not replay
        // seconds of ticks at once.
        self.accumulator = self.accumulator.min(self.time_step * 4.0);
        while self.accumulator >= self.time_step {
            self.accumulator -= self.time_step;
            self.tick();
        }
    }

    /// graphcore: set alpha (reheat) from outside.
    pub fn set_alpha(&mut self, alpha: f32) {
        self.alpha = alpha;
    }

    /// graphcore: the current alpha target.
    pub fn alpha_target(&self) -> f32 {
        self.alpha_target
    }

    /// graphcore: replace every node and link at once, degrees recounted.
    pub fn replace(&mut self, nodes: Vec<ForceNode>, links: Vec<ForceLink>) {
        self.nodes = nodes;
        for (i, node) in self.nodes.iter_mut().enumerate() {
            node.index = i;
        }
        self.degrees = vec![0; self.nodes.len()];
        self.links.clear();
        for link in links {
            self.add_link(link);
        }
    }

    /// Single physics tick at fixed timestep
    /// (graphcore: public, for tests and for settling a first layout)
    pub fn tick(&mut self) {
        // Alpha decay
        self.alpha += (self.alpha_target - self.alpha) * self.alpha_decay;

        // Apply forces (modify velocities)
        self.apply_many_body_force();
        self.apply_link_force();
        self.apply_anchor_force();
        self.apply_center_force();
        self.apply_collision_force();

        // Integration: match d3's order - decay velocity THEN add to position
        // d3 does: node.x += node.vx *= velocityDecay
        for node in &mut self.nodes {
            // Handle fixed nodes
            if let Some(fx) = node.fx {
                node.x = fx;
                node.vx = 0.0;
            } else {
                // D3 order: decay first, then update position
                node.vx *= self.velocity_decay;
                node.x += node.vx;
            }

            if let Some(fy) = node.fy {
                node.y = fy;
                node.vy = 0.0;
            } else {
                node.vy *= self.velocity_decay;
                node.y += node.vy;
            }
        }
    }

    /// Apply many-body force (n-body repulsion/attraction)
    /// Simple O(n²) implementation - for large graphs, use Barnes-Hut with quadtree
    fn apply_many_body_force(&mut self) {
        let config = match &self.many_body {
            Some(c) => c.clone(),
            None => return,
        };

        let n = self.nodes.len();
        let alpha = self.alpha;

        for i in 0..n {
            for j in (i + 1)..n {
                let dx = self.nodes[j].x - self.nodes[i].x;
                let dy = self.nodes[j].y - self.nodes[i].y;

                // Add jiggle to break symmetry when nodes overlap
                let dx = if dx == 0.0 { self.rng.jiggle() } else { dx };
                let dy = if dy == 0.0 { self.rng.jiggle() } else { dy };

                let dist_sq = dx * dx + dy * dy;
                let dist = dist_sq.sqrt();

                // Skip if beyond max distance
                if dist > config.distance_max {
                    continue;
                }

                // Clamp to min distance
                let dist = dist.max(config.distance_min);
                let dist_sq = dist * dist;

                // Force magnitude: strength * alpha / distance² (d3-force formula)
                // d3 uses: l = x*x + y*y; w = strengths[j] * alpha / l; node.vx += x * w;
                // where l is distance SQUARED and x/y are NOT normalized
                // graphcore: each node feels the other's strength, as in
                // d3 (`strengths[quad.data.index]`); equal strengths give
                // the original symmetric update.
                let si = self.nodes[i].strength.unwrap_or(config.strength);
                let sj = self.nodes[j].strength.unwrap_or(config.strength);
                let wi = sj * alpha / dist_sq;
                let wj = si * alpha / dist_sq;

                // Apply force (dx/dy are NOT normalized - this is how d3 does it)
                self.nodes[i].vx += dx * wi;
                self.nodes[i].vy += dy * wi;
                self.nodes[j].vx -= dx * wj;
                self.nodes[j].vy -= dy * wj;
            }
        }
    }

    /// Apply link force (spring constraints)
    /// Matches d3-force link.js implementation
    fn apply_link_force(&mut self) {
        let iterations = self.link_config.iterations;
        let alpha = self.alpha;

        for _ in 0..iterations {
            for link in &self.links {
                let source = link.source;
                let target = link.target;

                // D3 uses predicted positions: (x + vx) - like link.js:36-37
                let mut dx = (self.nodes[target].x + self.nodes[target].vx)
                    - (self.nodes[source].x + self.nodes[source].vx);
                let mut dy = (self.nodes[target].y + self.nodes[target].vy)
                    - (self.nodes[source].y + self.nodes[source].vy);

                // Add jiggle for overlapping nodes (d3 uses || jiggle)
                if dx == 0.0 {
                    dx = (self.rng.next() - 0.5) * JIGGLE;
                }
                if dy == 0.0 {
                    dy = (self.rng.next() - 0.5) * JIGGLE;
                }

                let l = (dx * dx + dy * dy).sqrt();

                // D3 formula: l = (l - distances[i]) / l * alpha * strengths[i]
                let l = (l - link.distance) / l * alpha * link.strength;

                // Scale the displacement vector
                let dx = dx * l;
                let dy = dy * l;

                // Bias based on node degrees (d3 link.js:67)
                let bias = self.degrees[source] as f32
                    / (self.degrees[source] + self.degrees[target]) as f32;

                // Apply to velocities (d3 link.js:41-44)
                self.nodes[target].vx -= dx * bias;
                self.nodes[target].vy -= dy * bias;
                self.nodes[source].vx += dx * (1.0 - bias);
                self.nodes[source].vy += dy * (1.0 - bias);
            }
        }
    }

    /// graphcore: forceX/forceY (d3-force/src/x.js, y.js) toward each
    /// node's anchor. A node anchor is read before any node moves this
    /// force, so the result does not depend on node order.
    fn apply_anchor_force(&mut self) {
        let alpha = self.alpha;
        let targets: Vec<Option<(f32, f32, f32, f32)>> = self
            .nodes
            .iter()
            .map(|node| {
                node.anchor.map(|a| {
                    let sy = a.strength_y.unwrap_or(a.strength);
                    match a.node {
                        Some(k) if k < self.nodes.len() => (self.nodes[k].x, self.nodes[k].y, a.strength, sy),
                        _ => (a.x, a.y, a.strength, sy),
                    }
                })
            })
            .collect();
        for (node, target) in self.nodes.iter_mut().zip(targets) {
            if let Some((x, y, sx, sy)) = target {
                node.vx += (x - node.x) * sx * alpha;
                node.vy += (y - node.y) * sy * alpha;
            }
        }
    }

    /// Apply centering force (keeps centroid at target position)
    fn apply_center_force(&mut self) {
        let config = match &self.center {
            Some(c) => c,
            None => return,
        };

        if self.nodes.is_empty() {
            return;
        }

        // Calculate centroid
        let mut cx = 0.0;
        let mut cy = 0.0;
        for node in &self.nodes {
            cx += node.x;
            cy += node.y;
        }
        let n = self.nodes.len() as f32;
        cx /= n;
        cy /= n;

        // Displacement to move centroid to target
        let dx = (config.x - cx) * config.strength;
        let dy = (config.y - cy) * config.strength;

        // Apply to all nodes
        for node in &mut self.nodes {
            node.x += dx;
            node.y += dy;
        }
    }

    /// Apply collision force (prevents node overlap)
    /// Based on d3-force collide implementation
    fn apply_collision_force(&mut self) {
        let config = match &self.collision {
            Some(c) => c.clone(),
            None => return,
        };

        let n = self.nodes.len();
        if n < 2 {
            return;
        }

        // Simple O(n²) collision detection - for large graphs use quadtree
        for _ in 0..config.iterations {
            for i in 0..n {
                for j in (i + 1)..n {
                    // Use predicted positions (x + vx, y + vy) like d3-force
                    let xi = self.nodes[i].x + self.nodes[i].vx;
                    let yi = self.nodes[i].y + self.nodes[i].vy;
                    let xj = self.nodes[j].x + self.nodes[j].vx;
                    let yj = self.nodes[j].y + self.nodes[j].vy;

                    let mut dx = xj - xi;
                    let mut dy = yj - yi;

                    // graphcore: boxes push apart along the axis they
                    // overlap least, split by area like d3's radius ratio.
                    let (hi, hj) = (self.nodes[i].half, self.nodes[j].half);
                    if hi.is_some() || hj.is_some() {
                        let r = |n: &ForceNode| if n.radius > 0.0 { n.radius } else { config.radius };
                        let (wi, ti) = hi.unwrap_or((r(&self.nodes[i]), r(&self.nodes[i])));
                        let (wj, tj) = hj.unwrap_or((r(&self.nodes[j]), r(&self.nodes[j])));
                        if dx == 0.0 {
                            dx = self.rng.jiggle();
                        }
                        if dy == 0.0 {
                            dy = self.rng.jiggle();
                        }
                        let ox = wi + wj - dx.abs();
                        let oy = ti + tj - dy.abs();
                        if ox > 0.0 && oy > 0.0 {
                            let (ai, aj) = (wi * ti, wj * tj);
                            let ratio = aj / (ai + aj);
                            if ox < oy {
                                let m = ox * dx.signum() * config.strength;
                                self.nodes[i].vx -= m * ratio;
                                self.nodes[j].vx += m * (1.0 - ratio);
                            } else {
                                let m = oy * dy.signum() * config.strength;
                                self.nodes[i].vy -= m * ratio;
                                self.nodes[j].vy += m * (1.0 - ratio);
                            }
                        }
                        continue;
                    }

                    // Add jiggle for perfectly overlapping nodes
                    if dx == 0.0 {
                        dx = self.rng.jiggle();
                    }
                    if dy == 0.0 {
                        dy = self.rng.jiggle();
                    }

                    let dist_sq = dx * dx + dy * dy;
                    let dist = dist_sq.sqrt();

                    // Use node radius if set, otherwise config radius
                    let ri = if self.nodes[i].radius > 0.0 {
                        self.nodes[i].radius
                    } else {
                        config.radius
                    };
                    let rj = if self.nodes[j].radius > 0.0 {
                        self.nodes[j].radius
                    } else {
                        config.radius
                    };
                    let min_dist = ri + rj;

                    if dist < min_dist {
                        // Collision detected - push nodes apart via velocity
                        let overlap = (min_dist - dist) / dist * config.strength;

                        // Distribute impulse based on radius ratio (like d3)
                        // rj² / (ri² + rj²) determines how much i moves vs j
                        let ri_sq = ri * ri;
                        let rj_sq = rj * rj;
                        let ratio = rj_sq / (ri_sq + rj_sq);

                        let move_x = dx * overlap;
                        let move_y = dy * overlap;

                        // Modify velocities, not positions (d3-force behavior)
                        self.nodes[i].vx -= move_x * ratio;
                        self.nodes[i].vy -= move_y * ratio;
                        self.nodes[j].vx += move_x * (1.0 - ratio);
                        self.nodes[j].vy += move_y * (1.0 - ratio);
                    }
                }
            }
        }
    }
}

impl Default for ForceGraph {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_basic_simulation() {
        let mut graph = ForceGraph::new();

        // Add two connected nodes
        let n0 = graph.add_node(ForceNode::new(0.0, 0.0));
        let n1 = graph.add_node(ForceNode::new(100.0, 0.0));
        graph.add_link(ForceLink::new(n0, n1).with_distance(50.0));

        // Run a few ticks
        for _ in 0..100 {
            graph.tick();
        }

        // Nodes should have moved closer to the target distance
        let dx = graph.nodes[1].x - graph.nodes[0].x;
        let dy = graph.nodes[1].y - graph.nodes[0].y;
        let dist = (dx * dx + dy * dy).sqrt();

        // Should be roughly around the target distance (with some tolerance)
        assert!(dist > 30.0 && dist < 80.0, "Distance was {}", dist);
    }

    #[test]
    fn test_alpha_decay() {
        let mut graph = ForceGraph::new();
        graph.add_node(ForceNode::new(0.0, 0.0));

        let initial_alpha = graph.alpha();
        for _ in 0..100 {
            graph.tick();
        }

        assert!(graph.alpha() < initial_alpha);
    }

    #[test]
    fn test_pinned_node() {
        let mut graph = ForceGraph::new();

        let mut pinned = ForceNode::new(0.0, 0.0);
        pinned.pin();
        let n0 = graph.add_node(pinned);
        let n1 = graph.add_node(ForceNode::new(10.0, 10.0));
        graph.add_link(ForceLink::new(n0, n1));

        for _ in 0..100 {
            graph.tick();
        }

        // Pinned node should not have moved
        assert_eq!(graph.nodes[n0].x, 0.0);
        assert_eq!(graph.nodes[n0].y, 0.0);
    }
}
