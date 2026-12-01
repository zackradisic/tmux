// Agent cards: optimizing-compilers' rounded_rect.glsl (its basic-block
// nodes), with the border colour and width per instance instead of the
// fixed #4b4b6d and 4 px, so a card can carry its state on its edge.
// Rounded rectangle shader with instancing
// Each instance is a node with position, size, color, and corner radius

@vs vs
// Per-vertex data (unit quad)
in vec2 position;

// Per-instance data
in vec2 inst_pos;      // Node center position in pixels
in vec2 inst_size;     // Node size (width, height) in pixels
in vec4 inst_color;    // Node color (RGBA)
in float inst_radius;  // Corner radius in pixels
in float inst_scale;   // Per-instance scale factor (1.0 = normal)
in vec4 inst_border;   // graphcore: border colour
in float inst_border_width; // graphcore: border width in pixels

// Uniforms
layout(binding = 0) uniform vs_params {
    vec2 screen_size;
    float scale;  // Scale factor for pixelation (1.0 = full res, 4.0 = 1/4 res)
    float iTime;
};

// Outputs to fragment shader
out vec4 color;
out vec2 local_pos;    // Position in local coordinates (-0.5 to 0.5)
out vec2 rect_size;    // Size in pixels (for SDF calculation in low-res space)
out float corner_radius;
out float time;
out vec4 border;
out float border_w;

void main() {
    border = inst_border;
    border_w = inst_border_width / scale;
    // Apply per-instance scale
    vec2 sized = inst_size * inst_scale;

    // Pass through to fragment shader
    time = iTime;
    color = inst_color;
    local_pos = position;  // -0.5 to 0.5
    // Scale down the size for SDF calculation in low-res space
    rect_size = sized / scale;
    corner_radius = inst_radius * inst_scale / scale;

    // Scale down position and size for low-res rendering
    vec2 scaled_pos = inst_pos / scale;
    vec2 scaled_size = sized / scale;
    vec2 scaled_screen = screen_size / scale;

    // Transform vertex from local space to pixel space, then to NDC
    vec2 pixel_pos = scaled_pos + position * scaled_size;

    // Convert pixel coordinates to NDC (-1 to 1)
    // Note: Y is flipped (0 at top, screen_height at bottom in pixel coords)
    vec2 ndc = vec2(
        (pixel_pos.x / scaled_screen.x) * 2.0 - 1.0,
        1.0 - (pixel_pos.y / scaled_screen.y) * 2.0
    );

    gl_Position = vec4(ndc, 0.0, 1.0);
}
@end

@fs fs
in vec4 color;
in vec2 local_pos;
in vec2 rect_size;
in float corner_radius;
in float time;
in vec4 border;
in float border_w;

out vec4 frag_color;

// Signed distance function for a rounded rectangle
// pos: position relative to rect center (in pixel units)
// half_size: half of the rectangle size
// radius: corner radius
float sdf_rounded_rect(vec2 pos, vec2 half_size, float radius) {
    // Adjust half_size by radius to get the inner rectangle
    vec2 q = abs(pos) - (half_size - radius);
    // Distance to the rounded corner
    return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
}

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

float cellular_noise( in vec2 x, float u, float v )
{
    vec2 p = floor(x);
    vec2 f = fract(x);

    float k = 1.0 + 63.0*pow(1.0-v,4.0);
    float va = 0.0;
    float wt = 0.0;
    for( int j=-2; j<=2; j++ )
    for( int i=-2; i<=2; i++ )
    {
        vec2  g = vec2( float(i), float(j) );
        vec3  o = hash3( p + g )*vec3(u,u,1.0);
        vec2  r = g - f + o.xy;
        float d = dot(r,r);
        float w = pow( 1.0-smoothstep(0.0,1.414,sqrt(d)), k );
        va += w*o.z;
        wt += w;
    }

    return va/wt;
}

void main() {
    // Border settings
    vec3 border_color = border.rgb;  // graphcore: was vec3(0.294, 0.294, 0.427), #4b4b6d
    // vec3 border_color = vec3(0, 0.949, 0.565) * 5.0;  // #00F290
    float border_width = border_w;  // graphcore: was 4.0

    // Convert local_pos (-0.5 to 0.5) to pixel coordinates relative to center
    vec2 pixel_pos = local_pos * rect_size;
    vec2 half_size = rect_size * 0.5;

    // Clamp corner radius to not exceed half the smaller dimension
    float max_radius = min(half_size.x, half_size.y);
    float radius = min(corner_radius, max_radius);

    // Calculate SDF distance
    float dist = sdf_rounded_rect(pixel_pos, half_size, radius);

    // Anti-aliasing using fwidth for screen-space derivatives
    float delta = fwidth(dist);
    float alpha = 1.0 - smoothstep(-delta, delta, dist);

    // Determine if we're in the border region
    // dist < 0 means inside the shape, dist > 0 means outside
    // Border is the region where dist is between -border_width and 0
    // graphcore: the original computed cellular noise here and then set it
    // to 1.0; skip the dead (and costly) call.
    float noise = 1.0;
    float inner_edge = -(border_width * noise);
    float border_blend = smoothstep(inner_edge - delta, inner_edge + delta, dist);

    border_color *= noise;

    // Mix between fill color and border color
    vec3 final_color = mix(color.rgb, border_color, border_blend);

    frag_color = vec4(final_color, color.a * alpha);
}
@end

@program card vs fs
