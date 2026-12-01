//! Spark particle system for glow sweep effects
//!
//! graphcore: copied from optimizing-compilers. Additions marked
//! `graphcore:`: a pixel scale (the original drew at 1x), bursts from a
//! card's outline, and sparks drawn as short streaks along their velocity
//! (the video's look) instead of dots.
//!
//! Sparks are rendered as short line segments using the existing LightningRenderer.

use crate::lightning::LightningSegment;
use crate::math::{Float2, Float4, float2, float4};

// ============================================================================
// Constants
// ============================================================================

/// Sparks emitted per second during sweep trail
const SPARK_TRAIL_RATE: f32 = 50.0;
/// Number of sparks in final burst
const SPARK_BURST_COUNT: usize = 30;
/// Minimum spark lifetime (seconds)
const SPARK_LIFETIME_MIN: f32 = 0.15;
/// Maximum spark lifetime (seconds)
const SPARK_LIFETIME_MAX: f32 = 0.4;
/// Minimum initial velocity (pixels/sec)
const SPARK_VELOCITY_MIN: f32 = 80.0;
/// Maximum initial velocity (pixels/sec)
const SPARK_VELOCITY_MAX: f32 = 250.0;
/// Gravity acceleration (pixels/sec^2, positive = downward)
const SPARK_GRAVITY: f32 = 400.0;
/// Diameter of spark circle (pixels)
const SPARK_WIDTH: f32 = 2.0 * 4.0;
/// HDR intensity multiplier for bloom
const SPARK_HDR_MULT: f32 = 3.0;
/// Spark color (cyan blue, same as edge beam)
const SPARK_COLOR: Float4 = Float4 {
    x: 11.0 / 255.0,
    y: 197.0 / 255.0,
    z: 230.0 / 255.0,
    w: 1.0,
};

// ============================================================================
// Data structures
// ============================================================================

/// A single spark particle
#[derive(Clone, Copy)]
struct SparkParticle {
    /// Current position (pixels)
    pos: Float2,
    /// Velocity (pixels/sec)
    vel: Float2,
    /// Remaining lifetime (seconds)
    lifetime: f32,
    /// Initial lifetime for fade calculation
    max_lifetime: f32,
}

/// Manages spark particles for trail and burst effects
pub struct SparkSystem {
    particles: Vec<SparkParticle>,
    /// Accumulator for trail emission timing
    trail_accumulator: f32,
    /// Simple RNG state (xorshift)
    rng_state: u32,
    /// graphcore: drawable pixels per point
    pub scale: f32,
    /// graphcore: colour (HDR), gravity (points/s², + down) and streak
    /// width, so the same system draws a working agent's embers.
    pub color: Float4,
    pub gravity: f32,
    pub width: f32,
}

impl SparkSystem {
    pub fn new() -> Self {
        Self {
            particles: Vec::with_capacity(256),
            trail_accumulator: 0.0,
            rng_state: 0x12345678,
            scale: 1.0,
            color: float4(SPARK_COLOR.x * SPARK_HDR_MULT, SPARK_COLOR.y * SPARK_HDR_MULT, SPARK_COLOR.z * SPARK_HDR_MULT, 1.0),
            gravity: SPARK_GRAVITY,
            width: SPARK_WIDTH * 0.5,
        }
    }

    /// Simple xorshift RNG returning value in [0, 1)
    fn rand(&mut self) -> f32 {
        let mut x = self.rng_state;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.rng_state = x;
        (x as f32) / (u32::MAX as f32)
    }

    /// Random value in [min, max]
    fn rand_range(&mut self, min: f32, max: f32) -> f32 {
        min + self.rand() * (max - min)
    }

    /// Emit trail sparks at the given position
    /// Call this every frame during sweep animation
    pub fn emit_trail(&mut self, pos: Float2, dt: f32) {
        self.trail_accumulator += dt * SPARK_TRAIL_RATE;

        while self.trail_accumulator >= 1.0 {
            self.trail_accumulator -= 1.0;
            self.emit_single(pos, false);
        }
    }

    /// Emit a burst of sparks at the given position
    /// Call this when sweep completes
    pub fn emit_burst(&mut self, pos: Float2) {
        for _ in 0..SPARK_BURST_COUNT {
            // for _ in
            // 0..self.rand_range(SPARK_BURST_COUNT as f32, SPARK_BURST_COUNT as f32 * 1.5) as usize
            // {
            self.emit_single(pos, true);
        }
    }

    /// graphcore: a burst from the outline of a `half`-sized box (a card,
    /// or a disc's bounding box) centred on `pos`, flying outward.
    pub fn emit_burst_around(&mut self, pos: Float2, half: Float2, count: usize) {
        for _ in 0..count {
            let angle = self.rand() * std::f32::consts::TAU;
            let (c, s) = (angle.cos(), angle.sin());
            // Where the ray from the centre leaves the box.
            let t = (half.x / c.abs().max(1e-3)).min(half.y / s.abs().max(1e-3));
            let start = float2(pos.x + c * t, pos.y + s * t);
            let lifetime = self.rand_range(SPARK_LIFETIME_MIN * 1.6, SPARK_LIFETIME_MAX * 1.6);
            let speed = self.rand_range(SPARK_VELOCITY_MIN, SPARK_VELOCITY_MAX) * 1.2 * self.scale;
            self.particles.push(SparkParticle {
                pos: start,
                vel: float2(c * speed, s * speed),
                lifetime,
                max_lifetime: lifetime,
            });
        }
    }

    /// graphcore: one ember rising off a flame: from a random point across
    /// `half_w` of `pos`, drifting up at `speed` (pixels/s) with some sway.
    pub fn emit_ember(&mut self, pos: Float2, half_w: f32, speed: f32) {
        let x = pos.x + (self.rand() * 2.0 - 1.0) * half_w;
        let lifetime = self.rand_range(0.9, 1.8);
        let up = speed * self.rand_range(0.6, 1.3);
        let side = (self.rand() * 2.0 - 1.0) * speed * 0.35;
        self.particles.push(SparkParticle {
            pos: float2(x, pos.y),
            vel: float2(side, -up),
            lifetime,
            max_lifetime: lifetime,
        });
    }

    /// Emit a single spark particle
    fn emit_single(&mut self, pos: Float2, is_burst: bool) {
        let lifetime = self.rand_range(SPARK_LIFETIME_MIN, SPARK_LIFETIME_MAX);

        // Random angle - trail sparks go mostly sideways/up, burst goes all directions
        let angle = if is_burst {
            // Full 360 degrees with upward bias
            let base_angle = self.rand() * std::f32::consts::TAU;
            // Bias toward upward (negative Y)
            base_angle - std::f32::consts::FRAC_PI_4
        } else {
            // Trail: mostly sideways with slight upward
            let spread = std::f32::consts::FRAC_PI_2; // 90 degree spread
            let base = -std::f32::consts::FRAC_PI_2; // pointing up
            base + (self.rand() - 0.5) * spread * 2.0
        };

        let speed = self.rand_range(SPARK_VELOCITY_MIN, SPARK_VELOCITY_MAX);
        let speed = if is_burst { speed * 1.5 } else { speed };

        let speed = speed * self.scale;
        let vel = float2(angle.cos() * speed, angle.sin() * speed);

        self.particles.push(SparkParticle {
            pos,
            vel,
            lifetime,
            max_lifetime: lifetime,
        });
    }

    /// Update particle physics
    pub fn update(&mut self, dt: f32) {
        // Update positions and apply gravity
        for particle in &mut self.particles {
            particle.vel.y += self.gravity * self.scale * dt;
            particle.pos.x += particle.vel.x * dt;
            particle.pos.y += particle.vel.y * dt;
            particle.lifetime -= dt;
        }

        // Remove dead particles
        self.particles.retain(|p| p.lifetime > 0.0);
    }

    /// Convert particles to lightning segments for rendering
    /// Uses point particles (start == end) so the shader renders them as circles
    pub fn to_segments(&self) -> Vec<LightningSegment> {
        self.particles
            .iter()
            .map(|p| {
                // Fade alpha based on remaining lifetime
                let t = (p.lifetime / p.max_lifetime).clamp(0.0, 1.0);
                let alpha = ease_out_quad(t);

                // HDR color with fade
                let color = float4(self.color.x, self.color.y, self.color.z, self.color.w * alpha);

                // graphcore: a streak behind the spark, along its velocity
                let tail = float2(p.pos.x - p.vel.x * 0.035, p.pos.y - p.vel.y * 0.035);
                LightningSegment::new(tail, p.pos, color, self.width * self.scale)
            })
            .collect()
    }

    /// Check if there are any active particles
    pub fn is_empty(&self) -> bool {
        self.particles.is_empty()
    }

    /// Clear all particles
    pub fn clear(&mut self) {
        self.particles.clear();
        self.trail_accumulator = 0.0;
    }
}

/// Quadratic ease out for smooth fade
fn ease_out_quad(t: f32) -> f32 {
    1.0 - (1.0 - t) * (1.0 - t)
}
