// Lightning bolt shader with instanced segments and dissolve effect

@vs vs
// Per-vertex data (unit quad for line segment)
in vec2 position;

// Per-instance data
in vec2 inst_start;      // Segment start (pixels)
in vec2 inst_end;        // Segment end (pixels)
in vec4 inst_color;      // HDR color
in float inst_width;     // Line width (pixels)
in float inst_dissolve;  // Dissolve progress [0,1]
in vec2 inst_noise_off;  // Noise UV offset for dissolve

// Uniforms
layout(binding = 0) uniform vs_params {
    vec2 screen_size;
    float iTime;
    float _pad;
};

// Outputs
out vec4 color;
out vec2 segment_uv;     // UV along segment (x: 0-1 along, y: -0.5 to 0.5 across)
out float dissolve;
out vec2 noise_offset;
out float line_width;

void main() {
    color = inst_color;
    dissolve = inst_dissolve;
    noise_offset = inst_noise_off;
    line_width = inst_width;

    vec2 dir = inst_end - inst_start;
    float len = length(dir);

    if (len < 0.001) {
        // Point particle — expand as square for circle rendering
        vec2 offset = vec2(position.x - 0.5, position.y); // both in [-0.5, 0.5]
        vec2 pixel_pos = inst_start + offset * inst_width;
        segment_uv = vec2(offset.x * 2.0, offset.y * 2.0); // [-1,1] range
        dissolve = -1.0; // flag: circle mode

        vec2 ndc = vec2(
            (pixel_pos.x / screen_size.x) * 2.0 - 1.0,
            1.0 - (pixel_pos.y / screen_size.y) * 2.0
        );
        gl_Position = vec4(ndc, 0.0, 1.0);
        return;
    }

    vec2 tangent = dir / len;
    vec2 normal = vec2(-tangent.y, tangent.x);

    // position.x: 0=start, 1=end; position.y: -0.5=left, 0.5=right
    vec2 pixel_pos = mix(inst_start, inst_end, position.x)
                   + normal * position.y * inst_width;

    segment_uv = vec2(position.x, position.y);

    // Convert to NDC
    vec2 ndc = vec2(
        (pixel_pos.x / screen_size.x) * 2.0 - 1.0,
        1.0 - (pixel_pos.y / screen_size.y) * 2.0
    );

    gl_Position = vec4(ndc, 0.0, 1.0);
}
@end

@fs fs
in vec4 color;
in vec2 segment_uv;
in float dissolve;
in vec2 noise_offset;
in float line_width;

out vec4 frag_color;      // location 0 — visual (HDR)
out vec4 frag_color_1;    // location 1 — distortion mask

// Hash function for pseudo-random values
float hash(vec2 p) {
    p = fract(p * vec2(123.34, 234.56));
    p += dot(p, p + 23.45);
    return fract(p.x * p.y);
}

// 2D Noise function
float noise(vec2 p) {
    vec2 i = floor(p);
    vec2 f = fract(p);
    vec2 u = f * f * (3.0 - 2.0 * f);

    float a = hash(i);
    float b = hash(i + vec2(1.0, 0.0));
    float c = hash(i + vec2(0.0, 1.0));
    float d = hash(i + vec2(1.0, 1.0));

    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

// Fractional Brownian Motion
float fbm(vec2 p) {
    float value = 0.0;
    float amplitude = 0.5;

    for (int i = 0; i < 4; i++) {
        value += amplitude * noise(p);
        p *= 2.0;
        amplitude *= 0.5;
    }

    return value;
}

void main() {
    // Circle particle mode (point particles with dissolve == -1)
    if (dissolve < 0.0) {
        float r = length(segment_uv); // circle SDF: 0 at center, 1 at edge

        // Perturb edge with noise for organic look
        float n = noise(segment_uv * 4.0 + noise_offset * 10.0) * 2.0 - 1.0; // [-1,1]
        float noisy_r = r + n * 0.15; // perturb radius

        if (noisy_r > 1.0) discard;

        // Soft circular edge with noise
        float circle_alpha = 1.0 - noisy_r * noisy_r;

        vec3 final_color = color.rgb;
        float final_alpha = circle_alpha * color.a;

        frag_color = vec4(final_color, final_alpha);
        frag_color_1 = frag_color * 2.5;
        return;
    }

    // Anti-alias across line width
    float dist = abs(segment_uv.y) * 2.0;  // 0 at center, 1 at edge
    float delta = fwidth(dist);
    float edge_alpha = 1.0 - smoothstep(1.0 - delta * 2.0, 1.0, dist);

    // Core glow: brighter in center
    float core = 1.0 - dist;
    core = pow(core, 0.5);  // Softer falloff

    // Dissolve effect using FBM noise
    vec2 noise_uv = segment_uv * vec2(4.0, 8.0) + noise_offset;
    float noise_val = fbm(noise_uv);

    // Threshold dissolve: pixels below threshold disappear
    float dissolve_threshold = dissolve;
    float dissolve_edge = 0.1;  // Soft edge width
    float dissolve_alpha = smoothstep(dissolve_threshold,
                                       dissolve_threshold + dissolve_edge,
                                       noise_val);
    dissolve_alpha = 1.0;

    // Bright edge at dissolve boundary (burning effect)
    float burn_glow = smoothstep(dissolve_threshold + dissolve_edge,
                                  dissolve_threshold, noise_val)
                    * smoothstep(dissolve_threshold - dissolve_edge * 2.0,
                                 dissolve_threshold, noise_val);

    // HDR color with bloom-friendly intensity
    vec3 base_color = color.rgb;
    vec3 burn_color = vec3(1.0, 0.9, 0.7) * 5.0;  // Bright white-yellow burn
    vec3 final_color = mix(base_color, burn_color, burn_glow * 0.5);
    final_color = base_color;
    final_color *= 8.3;

    // Boost core brightness for bloom
    // final_color *= (1.0 + core * 2.0);

    float final_alpha = edge_alpha * dissolve_alpha * color.a;

    frag_color = vec4(final_color, final_alpha);

    // Distortion mask: same as visual output
    frag_color_1 = frag_color * 2.5;
    // frag_color_1 = pow(frag_color, vec4(3.4));
}
@end

@program lightning vs fs
