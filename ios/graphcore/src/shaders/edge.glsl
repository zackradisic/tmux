// Edge/line shader with instancing
// Each instance is an edge connecting two points

@vs vs
// Per-vertex data (unit quad: -0.5 to 0.5 in x, 0 to 1 in y for line direction)
in vec2 position;

// Per-instance data
in vec2 inst_start;     // Start position in pixels
in vec2 inst_end;       // End position in pixels
in vec4 inst_color;     // Edge color (RGBA)
in float inst_width;    // Line width in pixels
in float inst_anim_start; // Absolute time when beam animation starts (-1 = inactive)

// Uniforms
layout(binding = 0) uniform vs_params {
    vec2 screen_size;
    float scale;  // Scale factor for pixelation
    float iTime;
};

// Outputs to fragment shader
out vec4 color;
out vec2 _edge_uv;       // UV for anti-aliasing (x: along edge, y: across edge)
out float line_width;   // Width for anti-aliasing in fragment shader
out float edge_len;     // Total edge length in pixels
out float time;
out float anim_start;   // Per-edge animation start time

void main() {
    color = inst_color;
    time = iTime;
    anim_start = inst_anim_start;

    // Scale for low-res rendering
    vec2 start = inst_start / scale;
    vec2 end = inst_end / scale;
    float width = inst_width / scale;
    vec2 screen = screen_size / scale;

    line_width = width;

    // Calculate edge direction and perpendicular
    vec2 dir = end - start;
    float len = length(dir);

    // Handle zero-length edges
    if (len < 0.001) {
        gl_Position = vec4(2.0, 2.0, 0.0, 1.0); // Off-screen
        return;
    }

    vec2 tangent = dir / len;
    vec2 normal = vec2(-tangent.y, tangent.x);

    // position.x is along the edge (0 = start, 1 = end)
    // position.y is across the edge (-0.5 = left, 0.5 = right)
    vec2 pixel_pos = mix(start, end, position.x) + normal * position.y * width;

    // Store UV for anti-aliasing
    _edge_uv = vec2(position.x * len, position.y);  // x in pixels along edge, y normalized across
    edge_len = len;

    // Convert to NDC
    vec2 ndc = vec2(
        (pixel_pos.x / screen.x) * 2.0 - 1.0,
        1.0 - (pixel_pos.y / screen.y) * 2.0
    );

    gl_Position = vec4(ndc, 0.0, 1.0);
}
@end

@fs fs
in vec4 color;
in vec2 _edge_uv;
in float line_width;
in float edge_len;
in float time;
in float anim_start;

out vec4 frag_color;   // location 0 — visual (unchanged)
out vec4 frag_color_1; // location 1 — distortion mask (beam velocity)

// Constants for FBM
const int OCTAVES = 6;

// Hash function for pseudo-random values
float hash(vec2 p) {
    p = fract(p * vec2(123.34, 234.56));
    p += dot(p, p + 23.45);
    return fract(p.x * p.y);
}

float hash3(vec2 p) {
    vec3 p3 = fract(vec3(p.xyx) * vec3(123.34, 234.56, 345.67));
    p3 += dot(p3, p3 + 34.56);
    return fract((p3.x + p3.y) * p3.z);
}

// 2D Noise function
float noise(vec2 p) {
    vec2 i = floor(p);
    vec2 f = fract(p);
    
    // Smoothing
    vec2 u = f * f * (3.0 - 2.0 * f);
    
    // Mix 4 corners
    float a = hash(i);
    float b = hash(i + vec2(1.0, 0.0));
    float c = hash(i + vec2(0.0, 1.0));
    float d = hash(i + vec2(1.0, 1.0));
    
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

// Fractional Brownian Motion (FBM)
float fbm(vec2 p) {
    float value = 0.0;
    float amplitude = 0.5;
    float frequency = 2.0;
    
    for (int i = 0; i < OCTAVES; i++) {
        value += amplitude * noise(p * frequency);
        amplitude *= 0.5;
        frequency *= 2.0;
    }
    
    return value;
}

float easeCubic(float x) {
    return x * x * x;
}

// basic derivative of easeCubic
float easeCubicVelocity(float x) {
    return 3.0f * x * x;
}

void main() {
    vec2 edge_uv = _edge_uv;
    // Anti-alias the edges perpendicular to the line
    // edge_uv.y goes from -0.5 to 0.5 across the line width
    float dist = abs(edge_uv.y) * 2.0;  // 0 at center, 1 at edge

    // Smooth falloff at edges
    float delta = fwidth(dist);
    float alpha = 1.0 - smoothstep(1.0 - delta * 2.0, 1.0, dist);

    // One-shot beam that travels along the edge (start → end).
    // Driven by anim_start: -1 = inactive, >= 0 = start time.
    float t = edge_uv.x / edge_len;
    t = easeCubic(t);

    float beam_speed = 1.5;  // edges per second
    float beam_width = 0.15;
    float beam = 0.0;

    float velocity = 0.0;
    float dt = 0.016; // ~1 frame at 60fps

    if (anim_start >= 0.0) {
        float elapsed = time - anim_start;
        float beam_pos = elapsed * beam_speed;
        float beam_pos_prev = (elapsed - dt) * beam_speed;
        if (beam_pos >= 0.0 && beam_pos < 1.0 + beam_width) {
            float d = abs(t - beam_pos);
            beam = 1.0 - smoothstep(0.0, beam_width, d);

            float d_prev = abs(t - beam_pos_prev);
            float beam_prev = 1.0 - smoothstep(0.0, beam_width, d_prev);
            velocity = abs(d - d_prev);
        }
    }

    float beam_alpha = mix(0.25, 2.0, beam);

    vec3 beam_color = vec3(11.0 / 255.0, 197.0 / 255.0, 230.0 / 255.0) * 5.0;
    vec3 final_color = mix(color.rgb, beam_color, beam);
    frag_color = vec4(final_color, color.a * alpha * beam_alpha);

    // Distortion mask: beam intensity × speed, alpha carries raw beam mask
    frag_color_1 = frag_color;
    // frag_color_1 = vec4(beam_color.xyz, beam) * alpha;
    // frag_color_1 = pow(vec4(vec3(beam * beam_speed), alpha * beam), vec4(2.4));
    // frag_color_1 = vec4(beam_color.xyz, smoothstep(0, 0.9, t) * beam);
    // frag_color_1 = vec4(beam_color.xyz, beam) * smoothstep(0, 0.9, t) * beam;
    // frag_color_1 = vec4(velocity * 100.0);
}
@end

@program edge vs fs
