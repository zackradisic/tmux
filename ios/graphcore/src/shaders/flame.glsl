// A working agent's flame. The technique is the owner's own fire, copied:
//
// - ~/elemental_lil_guys/src/shaders/fire_breath.glsl: hash31 / noise3 /
//   fbm (verbatim below), the noise-warped radius (`rr = r * (1 + (0.5 - n)
//   * 0.9)`), the dissolve `mask = shape * mix(1, pow(n, power), amount)`
//   and the three-stop HDR ramp with its edges (fire_breath.rs:87-90).
// - ~/Code/fullthrottle_typing/src/shaders/fire.glsl: the noise scrolls UP
//   the flame (`uv + time * vec2(0, -scroll_speed)`), per-instance seed
//   offset so neighbours never burn in step, red / orange / white-hot ramp.
// - ~/elemental_lil_guys/src/shaders/flame_orb.glsl `flame_map`: licks only
//   at the top (`topness`), the base stays a clean round shape.
//
// The shape is a teardrop standing on the instance anchor (the node's
// centre, or a card's top edge). Everything is windowed to exactly zero
// before the quad's edges, so the quad never shows.

@vs vs
in vec2 position;          // unit quad, -0.5 .. 0.5

in vec2 inst_pos;          // base of the flame, pixels
in vec2 inst_size;         // width, height of the flame, pixels
in vec4 inst_tint;         // rgb tint; a = 0 tint ramp, 1 fire palette
in vec4 inst_params;       // x seed, y intensity, z base depth (fraction of height below the anchor), w unused

layout(binding = 0) uniform vs_params {
    vec2 screen_size;
    float iTime;
    float _pad;
};

out vec2 lp;               // x -1..1, y from -depth (bottom) to 1 (tip)
out vec4 tint;
out vec4 params;
out float time;

void main() {
    tint = inst_tint;
    params = inst_params;
    time = iTime;
    float depth = inst_params.z;
    // The quad spans [-depth, 1] in flame height, [-1, 1] across.
    float y01 = position.y + 0.5;                 // 0 bottom .. 1 top (pre-flip)
    lp = vec2(position.x * 2.0, mix(-depth, 1.0, y01));
    vec2 pixel = vec2(inst_pos.x + position.x * inst_size.x,
                      inst_pos.y - lp.y * inst_size.y);
    vec2 ndc = vec2((pixel.x / screen_size.x) * 2.0 - 1.0, 1.0 - (pixel.y / screen_size.y) * 2.0);
    gl_Position = vec4(ndc, 0.0, 1.0);
}
@end

@fs fs
in vec2 lp;
in vec4 tint;
in vec4 params;
in float time;

out vec4 frag_color;

float hash31(vec3 p) {
    p = fract(p * 0.3183099 + vec3(0.1, 0.2, 0.3));
    p *= 17.0;
    return fract(p.x * p.y * p.z * (p.x + p.y + p.z));
}

float noise3(vec3 p) {
    vec3 i = floor(p);
    vec3 f = fract(p);
    vec3 u = f * f * (3.0 - 2.0 * f);
    float n000 = hash31(i + vec3(0.0, 0.0, 0.0));
    float n100 = hash31(i + vec3(1.0, 0.0, 0.0));
    float n010 = hash31(i + vec3(0.0, 1.0, 0.0));
    float n110 = hash31(i + vec3(1.0, 1.0, 0.0));
    float n001 = hash31(i + vec3(0.0, 0.0, 1.0));
    float n101 = hash31(i + vec3(1.0, 0.0, 1.0));
    float n011 = hash31(i + vec3(0.0, 1.0, 1.0));
    float n111 = hash31(i + vec3(1.0, 1.0, 1.0));
    return mix(mix(mix(n000, n100, u.x), mix(n010, n110, u.x), u.y),
               mix(mix(n001, n101, u.x), mix(n011, n111, u.x), u.y), u.z);
}

float fbm(vec3 p) {
    float v = 0.0;
    float a = 0.5;
    for (int i = 0; i < 4; i++) {
        v += a * noise3(p);
        p = p * 2.03 + vec3(7.7, 3.1, 9.4);
        a *= 0.5;
    }
    return v;
}

void main() {
    float seed = params.x * 37.0;
    float intensity = params.y;
    float depth = params.z;
    float x = lp.x;
    float y = lp.y;

    // fire_breath.rs defaults: noise_tiling 2.2, scroll 1.6, power 2.4.
    const float TILING = 2.2;
    const float SCROLL = 1.6;
    const float POWER = 2.4;
    const float AMOUNT = 1.0;

    // Upward-scrolling noise (sample at y - t: features travel up).
    float n = fbm(vec3(x * TILING * 1.2, y * TILING * 1.6 - time * SCROLL, seed + time * 0.3));
    n = smoothstep(0.18, 0.82, n);

    // Teardrop: round below the anchor, tapering to the tip, licks at the top.
    float topness = smoothstep(0.0, 0.9, y);
    float xd = x + (n - 0.5) * 0.85 * topness;
    float yn = clamp(y, 0.0, 1.0);
    float width = 0.82 * pow(1.0 - yn, 0.9);
    // Round bottom: an ellipse from the anchor down to -depth.
    float below = y < 0.0 ? sqrt(max(1.0 - (y / max(depth, 1e-3)) * (y / max(depth, 1e-3)), 0.0)) : 1.0;
    width *= below;
    float rr = abs(xd) / max(width, 1e-3) * (1.0 + (0.5 - n) * 0.9 * topness);
    float shape = smoothstep(1.0, 0.30, rr);

    float powered = pow(max(n, 1e-4), POWER);
    // Dissolve into tongues toward the tip (more there than at the root).
    float mask = shape * mix(1.0, min(powered * 2.2, 1.0), AMOUNT * topness);

    // Window: zero well inside the quad on every side.
    float win = (1.0 - smoothstep(0.80, 0.97, abs(x)))
              * (1.0 - smoothstep(0.86, 0.98, y))
              * smoothstep(-depth, -depth * 0.80, y);
    mask *= win;

    // Ramp (fire_breath.rs:87-90): red -> orange -> white-hot.
    vec3 lo = vec3(1.0, 0.15, 0.0);
    vec3 mid = vec3(1.0, 0.55, 0.05);
    vec3 hi = vec3(1.0, 0.9, 0.7);
    if (tint.a < 0.5) {
        // Tinted: the same three stops from the status colour.
        lo = tint.rgb * 0.55;
        mid = tint.rgb;
        hi = mix(tint.rgb, vec3(1.0), 0.35);
    }
    // Heat: the mask, cooling with height, so white-hot is only the dense
    // root and the body shows the ramp and the carved noise.
    float heat = mask * mix(1.0, 0.55, clamp(y, 0.0, 1.0));
    vec3 color = mix(lo, mid, smoothstep(0.05, 0.40, heat));
    color = mix(color, hi, smoothstep(0.78, 1.0, heat));

    // Additive: alpha 0 leaves what is below.
    frag_color = vec4(color * intensity * mask, 0.0);
}
@end

@program flame vs fs
