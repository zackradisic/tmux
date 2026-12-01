// Cluster blobs as metaballs. Every agent splats a smooth kernel into a
// low-resolution field (rgb = cluster colour x weight, a = weight, added);
// the composite pass thresholds the field into a soft fill with a bright
// rim and writes it over the background into the HDR texture.

@vs splat_vs
in vec2 position;          // unit quad, -0.5 .. 0.5
in vec2 inst_pos;          // pixels
in float inst_radius;      // kernel radius, pixels
in float inst_weight;
in vec4 inst_color;

layout(binding = 0) uniform splat_params {
    vec2 screen_size;
};

out vec2 local;
out vec4 color;
out float weight;

void main() {
    local = position * 2.0;
    color = inst_color;
    weight = inst_weight;
    vec2 pixel_pos = inst_pos + position * 2.0 * inst_radius;
    vec2 ndc = vec2((pixel_pos.x / screen_size.x) * 2.0 - 1.0, 1.0 - (pixel_pos.y / screen_size.y) * 2.0);
    gl_Position = vec4(ndc, 0.0, 1.0);
}
@end

@fs splat_fs
in vec2 local;
in vec4 color;
in float weight;
out vec4 frag_color;

void main() {
    float q = dot(local, local);
    float w = q < 1.0 ? (1.0 - q) * (1.0 - q) : 0.0;
    w *= weight;
    frag_color = vec4(color.rgb * w, w);
}
@end

@vs comp_vs
void main() {
    const vec2 positions[6] = vec2[6](
        vec2(-1.0, -1.0), vec2(1.0, -1.0), vec2(-1.0, 1.0),
        vec2(-1.0, 1.0), vec2(1.0, -1.0), vec2(1.0, 1.0)
    );
    gl_Position = vec4(positions[gl_VertexIndex], 0.0, 1.0);
}
@end

@fs comp_fs
layout(binding = 0) uniform texture2D field_tex;
layout(binding = 0) uniform sampler field_smp;
layout(binding = 1) uniform comp_params {
    vec2 target_size;
    float threshold;
    float fill;
};
out vec4 frag_color;

void main() {
    vec2 uv = gl_FragCoord.xy / target_size;
    vec4 f = texture(sampler2D(field_tex, field_smp), uv);
    float field = f.a;
    vec3 col = f.rgb / max(field, 1e-4);
    float fw = max(fwidth(field), 1e-4);
    float inside = smoothstep(threshold - fw, threshold + fw, field);
    // The rim: a thin band at the threshold, and a faint outer haze.
    float rim = 1.0 - smoothstep(0.0, fw * 1.6, abs(field - threshold));
    float haze = smoothstep(0.0, threshold, field) * (1.0 - inside) * 0.18;
    float a = inside * fill;
    vec3 rgb = col * (a * 0.9 + rim * 0.55 + haze * 0.35);
    frag_color = vec4(rgb, a);
}
@end

@program blob_splat splat_vs splat_fs
@program blob_composite comp_vs comp_fs
