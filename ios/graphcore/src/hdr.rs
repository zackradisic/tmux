//! HDR rendering with bloom compositing
//!
//! Final pass that combines the HDR scene texture with the bloom texture

use sokol::gfx as sg;

use crate::shaders::hdr_bloom;

/// Helper to create a view for a texture (for sampling in shaders)
fn make_texture_view(image: sg::Image) -> sg::View {
    sg::make_view(&sg::ViewDesc {
        texture: sg::TextureViewDesc {
            image,
            ..Default::default()
        },
        ..Default::default()
    })
}

pub struct Hdr {
    /// All previous passes (except bloom) write to this texture (RGBA16F)
    pub texture: sg::Image,
    /// The output of the bloom pass, blended with the actual texture
    pub bloom_texture: sg::Image,
    /// Sampler state for the textures
    pub sampler: sg::Sampler,
    /// Pipeline state for HDR rendering
    pub pipeline: sg::Pipeline,

    pub texture_view: sg::View,
    pub bloom_view: sg::View,
}

impl Hdr {
    /// HDR texture format (16-bit float per channel)
    pub const FORMAT: sg::PixelFormat = sg::PixelFormat::Rgba16f;
    /// Surface format for final output (8-bit per channel)
    pub const SURFACE_FORMAT: sg::PixelFormat = sg::PixelFormat::Bgra8;
    /// Multisampling count for anti-aliasing (optional)
    pub const SAMPLE_COUNT: i32 = 1;

    pub fn new(actual_texture: sg::Image, bloom_texture: sg::Image) -> Self {
        let sampler = sg::make_sampler(&sg::SamplerDesc {
            label: c"hdr_sampler".as_ptr(),
            min_filter: sg::Filter::Linear,
            mag_filter: sg::Filter::Linear,
            wrap_u: sg::Wrap::ClampToEdge,
            wrap_v: sg::Wrap::ClampToEdge,
            ..Default::default()
        });

        // Create pipeline - note: no vertex attributes needed, uses gl_VertexIndex
        let pipeline = sg::make_pipeline(&sg::PipelineDesc {
            label: c"hdr_bloom".as_ptr(),
            shader: sg::make_shader(&hdr_bloom::hdr_bloom_shader_desc(sg::query_backend())),
            layout: sg::VertexLayoutState::default(), // No vertex attributes
            sample_count: Self::SAMPLE_COUNT,
            colors: {
                let mut colors: [sg::ColorTargetState; sg::MAX_COLOR_ATTACHMENTS] =
                    Default::default();
                colors[0].pixel_format = Self::SURFACE_FORMAT;
                colors
            },
            color_count: 1,
            ..Default::default()
        });

        let bloom_view = make_texture_view(bloom_texture);
        let texture_view = make_texture_view(actual_texture);

        Self {
            texture: actual_texture,
            bloom_texture,
            sampler,
            pipeline,
            texture_view,
            bloom_view,
        }
    }

    /// graphcore: the swapchain is the app's drawable, passed in (no sokol_app).
    pub fn render(&self, swapchain: sg::Swapchain, background: sg::Color) {
        // Begin render pass targeting the swapchain
        let mut colors: [sg::ColorAttachmentAction; sg::MAX_COLOR_ATTACHMENTS] = Default::default();
        colors[0] = sg::ColorAttachmentAction {
            load_action: sg::LoadAction::Clear,
            clear_value: background,
            ..Default::default()
        };

        sg::begin_pass(&sg::Pass {
            label: c"hdr_bloom".as_ptr(),
            swapchain,
            action: sg::PassAction {
                colors,
                ..Default::default()
            },
            ..Default::default()
        });

        // Apply the HDR pipeline
        sg::apply_pipeline(self.pipeline);

        // Bind the bloom and main textures
        let mut bindings = sg::Bindings::default();
        bindings.views[hdr_bloom::VIEW_BLOOM_TEXTURE] = self.bloom_view;
        bindings.views[hdr_bloom::VIEW_ACTUAL_TEXTURE] = self.texture_view;
        bindings.samplers[hdr_bloom::SMP_BLOOM_SAMPLER] = self.sampler;
        bindings.samplers[hdr_bloom::SMP_ACTUAL_SAMPLER] = self.sampler;

        sg::apply_bindings(&bindings);

        // Draw fullscreen quad (6 vertices generated in shader via gl_VertexIndex)
        sg::draw(0, 6, 1);

        sg::end_pass();
    }
}
