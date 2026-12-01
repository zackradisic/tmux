@vs vs
in vec2 position;
in vec2 texcoord0;

out vec2 texcoord;

void main() {
    gl_Position = vec4(position, 0.0, 1.0);
    texcoord = texcoord0;
}
@end

@fs fs
layout(binding = 0) uniform texture2D tex;
layout(binding = 0) uniform sampler samp;
layout(binding = 2) uniform fs_params {
    vec2 ImageRes;
};

in vec2 texcoord;
out vec4 frag_color;

void main() {
    vec2 pixelSize = vec2(1.0) / (ImageRes * 1.0);
    float x = pixelSize.x;
    float y = pixelSize.y;

    vec4 a = texture(sampler2D(tex, samp), vec2(texcoord.x - 2.0 * x, texcoord.y + 2.0 * y));
    vec4 b = texture(sampler2D(tex, samp), vec2(texcoord.x, texcoord.y + 2.0 * y));
    vec4 c = texture(sampler2D(tex, samp), vec2(texcoord.x + 2.0 * x, texcoord.y + 2.0 * y));

    vec4 d = texture(sampler2D(tex, samp), vec2(texcoord.x - 2.0 * x, texcoord.y));
    vec4 e = texture(sampler2D(tex, samp), vec2(texcoord.x, texcoord.y));
    vec4 f = texture(sampler2D(tex, samp), vec2(texcoord.x + 2.0 * x, texcoord.y));

    vec4 g = texture(sampler2D(tex, samp), vec2(texcoord.x - 2.0 * x, texcoord.y - 2.0 * y));
    vec4 h = texture(sampler2D(tex, samp), vec2(texcoord.x, texcoord.y - 2.0 * y));
    vec4 i = texture(sampler2D(tex, samp), vec2(texcoord.x + 2.0 * x, texcoord.y - 2.0 * y));

    vec4 j = texture(sampler2D(tex, samp), vec2(texcoord.x - x, texcoord.y + y));
    vec4 k = texture(sampler2D(tex, samp), vec2(texcoord.x + x, texcoord.y + y));
    vec4 l = texture(sampler2D(tex, samp), vec2(texcoord.x - x, texcoord.y - y));
    vec4 m = texture(sampler2D(tex, samp), vec2(texcoord.x + x, texcoord.y - y));

    vec4 calculated_color = vec4(0.0);
    calculated_color += e * 0.125;
    calculated_color += (a + c + g + i) * 0.03125;
    calculated_color += (b + d + f + h) * 0.0625;
    calculated_color += (j + k + l + m) * 0.125;

    frag_color = vec4(calculated_color.xyz, 1.0);
}
@end

@program bloomDownsample vs fs
