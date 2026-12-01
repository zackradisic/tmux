// An agent: a glowing SDF disc, instanced. Derived from rounded_rect.glsl
// (same unit quad, pixel-space instance data, y-down NDC conversion), with
// the rectangle SDF swapped for a circle, an HDR core for the bloom pass
// to pick up, a soft halo, a ring for unread, a ripple for needs-input and
// a slow pulse while working.

@vs vs
in vec2 position;          // unit quad, -0.5 .. 0.5

in vec2 inst_pos;          // centre, pixels
in float inst_radius;      // disc radius, pixels
in float inst_phase;       // per-node phase, so pulses do not march in step
in vec4 inst_color;        // linear rgb, a = opacity
in vec4 inst_flags;        // x unread ring, y needs-input ripple, z working pulse, w highlight
in vec4 inst_ring;         // ring colour

layout(binding = 0) uniform vs_params {
    vec2 screen_size;
    float scale;
    float iTime;
};

out vec4 color;
out vec4 flags;
out vec4 ring;
out vec2 local;            // pixels from the centre
out float radius;
out float phase;
out float time;
out float extent;

// The quad covers the halo and the ripple, not just the disc.
const float REACH = 3.2;

void main() {
    color = inst_color;
    flags = inst_flags;
    ring = inst_ring;
    radius = inst_radius / scale;
    phase = inst_phase;
    time = iTime;
    float half_extent = radius * REACH + 6.0;
    extent = half_extent;
    local = position * 2.0 * half_extent;
    vec2 pixel_pos = inst_pos / scale + local;
    vec2 screen = screen_size / scale;
    vec2 ndc = vec2((pixel_pos.x / screen.x) * 2.0 - 1.0, 1.0 - (pixel_pos.y / screen.y) * 2.0);
    gl_Position = vec4(ndc, 0.0, 1.0);
}
@end

@fs fs
in vec4 color;
in vec4 flags;
in vec4 ring;
in vec2 local;
in float radius;
in float phase;
in float time;
in float extent;

out vec4 frag_color;

void main() {
    float len = length(local);
    float d = len - radius;
    float aa = max(fwidth(d), 0.75);

    float pulse = 1.0 + flags.z * 0.35 * sin(time * 2.6 + phase);
    float highlight = 1.0 + flags.w * 0.8;

    // Core: brighter toward the centre, past 1.0 so bloom catches it.
    float fill = 1.0 - smoothstep(-aa, aa, d);
    float t = clamp(len / max(radius, 1.0), 0.0, 1.0);
    vec3 core = color.rgb * mix(2.1, 0.95, t * t) * pulse * highlight;

    // Everything outside the disc is windowed to exactly zero well inside
    // the quad (the inscribed circle), so no residue marks its square edge
    // even after the 8-bit drawable and a levels push.
    float window = 1.0 - smoothstep(extent * 0.55, extent * 0.92, len);

    // Halo: additive (alpha 0), falls off over about half a radius.
    float halo = exp(-max(d, 0.0) / max(radius * 0.45, 1.5)) * 0.45 * pulse * highlight * window;
    vec3 glow = color.rgb * halo * (1.0 - fill);

    // Unread: a thin bright ring just outside the disc.
    float ring_r = radius + max(3.0, radius * 0.35);
    float ring_d = abs(len - ring_r) - max(0.9, radius * 0.08);
    float ring_a = flags.x * (1.0 - smoothstep(-aa, aa, ring_d));
    vec3 ring_col = ring.rgb * 2.4 * ring_a;

    // Needs input: a ripple that leaves the disc and fades.
    float k = fract(time * 0.55 + phase * 0.1);
    float rip_r = radius * (1.15 + k * 1.9);
    float rip_d = abs(len - rip_r) - max(0.8, radius * 0.06);
    float rip_a = flags.y * (1.0 - smoothstep(-aa, aa, rip_d)) * (1.0 - k) * (1.0 - k);
    vec3 rip_col = color.rgb * 2.0 * rip_a;

    float alpha = fill * color.a;
    vec3 rgb = core * alpha + (glow + (ring_col + rip_col) * window) * color.a;
    frag_color = vec4(rgb, alpha);
}
@end

@program agent_node vs fs
