@vs vs
void main() {
    // Generate full-screen quad vertices from vertex ID
    const vec2 positions[6] = vec2[6](
        vec2(-1.0, -1.0),
        vec2( 1.0, -1.0),
        vec2(-1.0,  1.0),
        vec2(-1.0,  1.0),
        vec2( 1.0, -1.0),
        vec2( 1.0,  1.0)
    );

    gl_Position = vec4(positions[gl_VertexIndex], 0.0, 1.0);
}
@end

@fs fs

layout(binding = 0) uniform texture2D bloom_texture;  // @location(0)
layout(binding = 1) uniform texture2D actual_texture; // @location(1)
layout(binding = 0) uniform sampler bloom_sampler;
layout(binding = 1) uniform sampler actual_sampler;

out vec4 frag_color;

vec3 aces_tone_map(vec3 hdr) {
    mat3 m1 = mat3(
        vec3(0.59719, 0.07600, 0.02840),
        vec3(0.35458, 0.90834, 0.13383),
        vec3(0.04823, 0.01566, 0.83777)
    );
    mat3 m2 = mat3(
        vec3(1.60475, -0.10208, -0.00327),
        vec3(-0.53108, 1.10813, -0.07276),
        vec3(-0.07367, -0.00605, 1.07602)
    );
    vec3 v = m1 * hdr;
    vec3 a = v * (v + 0.0245786) - 0.000090537;
    vec3 b = v * (0.983729 * v + 0.4329510) + 0.238081;
    return clamp(m2 * (a / b), vec3(0.0), vec3(1.0));
}

vec4 chromatic_aberration(vec2 uv, texture2D tex, sampler samp) {
    float roff = 0.009 * 2.0;
    float goff = 0.004 * 1.5;
    float boff = -0.003;

    vec2 direction = (uv - vec2(0.5)) * 1.0;

    vec4 color;
    color.r = texture(sampler2D(tex, samp), uv + direction * roff).r;
    color.g = texture(sampler2D(tex, samp), uv + direction * goff).g;
    color.b = texture(sampler2D(tex, samp), uv + direction * boff).b;
    color.a = 1.0;

    return color;
}


/*
void main() {
    ivec2 texSize = textureSize(sampler2D(bloom_texture, bloom_sampler), 0);
    vec2 uv = gl_FragCoord.xy / vec2(texSize);
    
    // vec4 color1 = texture(sampler2D(bloom_texture, bloom_sampler), uv);
    vec4 color2 = texture(sampler2D(actual_texture, actual_sampler), uv);
    // vec4 blendedColor = vec4(color1.xyz + color2.xyz, 1.0);
    
    // You can uncomment to apply chromatic aberration for additional effect
    vec4 bloomWithAberration = chromatic_aberration(uv, bloom_texture, bloom_sampler);
    vec4 blendedColor = vec4(bloomWithAberration.xyz + color2.xyz, 1.0);
    
    frag_color = blendedColor;
    // Uncomment to enable tone mapping:
    // frag_color = vec4(aces_tone_map(blendedColor.xyz), blendedColor.w);
}
*/

void main() {
    ivec2 texSize = textureSize(sampler2D(bloom_texture, bloom_sampler), 0);
    vec2 uv = gl_FragCoord.xy / vec2(texSize);
    vec2 texelSize = 1.0 / vec2(texSize);

    // Bloom blur (5x5 with chromatic aberration)
    vec4 bloom = vec4(0.0);
    for(int y = -2; y <= 2; y++) {
        for(int x = -2; x <= 2; x++) {
            vec2 offset = vec2(float(x), float(y)) * texelSize;
            float weight = max(0.0, 1.0 - length(vec2(x, y)) / 3.0);
            bloom += chromatic_aberration(uv + offset, bloom_texture, bloom_sampler) * weight;
        }
    }
    bloom /= 9.0;

    vec4 scene = texture(sampler2D(actual_texture, actual_sampler), uv);
    // graphcore: half a step of noise before the 8-bit drawable, so faint
    // gradients (halos, bloom tails) dither instead of banding into rings.
    float n = fract(sin(dot(gl_FragCoord.xy, vec2(12.9898, 78.233))) * 43758.5453) - 0.5;
    frag_color = vec4(bloom.xyz + scene.xyz + n / 255.0, 1.0);
}
@end

@program hdr_bloom vs fs
