// Vertex shader
@vs vs
in vec2 position;
in vec2 texcoord0;

out vec2 texcoord;

void main() {
    gl_Position = vec4(position, 0.0, 1.0);
    texcoord = texcoord0;
}
@end

// Fragment shader
@fs fs
layout(binding = 0) uniform texture2D tex;
layout(binding = 1) uniform sampler samp;
layout(binding = 2) uniform fs_params {
    float BrightnessThreshold;
};

in vec2 texcoord;
out vec4 frag_color;

void main() {
    float threshold = BrightnessThreshold;
    
    // Sample the texture
    vec4 color = texture(sampler2D(tex, samp), texcoord);
    
    // Calculate brightness using luminance formula
    float brightness = dot(color.rgba, vec4(0.2126, 0.7152, 0.0722, 1.0));

    // METHOD 1: 
    // Apply brightness threshold
    // if (brightness > threshold) {
    //     frag_color = vec4(color.rgb, 1.0);
    // } else {
    //     frag_color = vec4(0.0, 0.0, 0.0, 0.0);
    // }

    // METHOD 2:
    // Apply soft threshold instead of hard cutoff
    float softThreshold = 0.01; // Adjust as needed
    float contribution = max(0.0, brightness - threshold);
    contribution = smoothstep(0.0, softThreshold, contribution);
    frag_color = vec4(color.rgb * contribution, 1.0);

    // METHOD 3:
    // float softThreshold = 0.01; // Adjust as needed
    // float contribution = max(0.0, brightness - threshold);
    // contribution = smoothstep(0.0, threshold, contribution);
    // frag_color = vec4(color.rgb * contribution, 1.0);
}
@end

@program hdrBloomExtract vs fs
