@vs vs_main
in vec2 position;
in vec2 texcoord0;

out vec2 texcoord;

void main() {
    gl_Position = vec4(position, 0.0, 1.0);
    texcoord = texcoord0;
}
@end

@fs fs_main
layout(binding = 0) uniform texture2D inputImage;
layout(binding = 1) uniform sampler samp;
layout(binding = 2) uniform fs_params {
    float filterRadius;
};
layout(binding = 3) uniform fs_params2 { 
    vec2 resolution; 
};

in vec2 texcoord;
out vec4 frag_color;

void main() {
    float aspect = resolution.x / resolution.y;
    float x = (1.0 / resolution.x) * filterRadius;
    float y = (1.0 / resolution.y) * filterRadius;

    vec4 a = texture(sampler2D(inputImage, samp), vec2(texcoord.x - x, texcoord.y + y));
    vec4 b = texture(sampler2D(inputImage, samp), vec2(texcoord.x, texcoord.y + y));
    vec4 c = texture(sampler2D(inputImage, samp), vec2(texcoord.x + x, texcoord.y + y));

    vec4 d = texture(sampler2D(inputImage, samp), vec2(texcoord.x - x, texcoord.y));
    vec4 e = texture(sampler2D(inputImage, samp), vec2(texcoord.x, texcoord.y));
    vec4 f = texture(sampler2D(inputImage, samp), vec2(texcoord.x + x, texcoord.y));

    vec4 g = texture(sampler2D(inputImage, samp), vec2(texcoord.x - x, texcoord.y - y));
    vec4 h = texture(sampler2D(inputImage, samp), vec2(texcoord.x, texcoord.y - y));
    vec4 i = texture(sampler2D(inputImage, samp), vec2(texcoord.x + x, texcoord.y - y));

    // Weighted box filter
    //  1   | 1 2 1 |
    // -- * | 2 4 2 |
    // 16   | 1 2 1 |
    vec4 calculated_color = e * 4.0;
    calculated_color += (b + d + f + h) * 2.0;
    calculated_color += (a + c + g + i);
    calculated_color *= 1.0 / 16.0;

    frag_color = vec4(calculated_color.rgb, 1.0);
}
@end

@program bloomUpsample vs_main fs_main
