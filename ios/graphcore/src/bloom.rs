//! Bloom effect implementation using multi-pass rendering
//!
//! Pipeline: Extract bright pixels -> Downsample chain -> Upsample chain

use sokol::gfx as sg;

use crate::mip_chain::{MipChain, MipChainPass, make_color_attachment_view, make_texture_view};
use crate::shaders::hdr_bloom_extract;

pub struct Bloom {
    extract_texture: sg::Image,
    extract_pip: sg::Pipeline,
    extract_bindings: sg::Bindings,
    extract_attachments: sg::Attachments,
    mip_pass: MipChainPass,
}

impl Bloom {
    pub const NUMBER_OF_MIPS: usize = 2;
    pub const FILTER_RADIUS: f32 = 3.0;
    pub const BRIGHTNESS_THRESHOLD: f32 = 2.0;
    pub const FORMAT: sg::PixelFormat = sg::PixelFormat::Rgba16f;

    /// Create a new Bloom effect.
    /// - `hdr_output`: The HDR texture that previous passes write to (scene content)
    /// - `bloom_output`: The texture to write the final bloom result to
    /// - `mip_chain`: Shared mip chain resources
    pub fn new(
        hdr_output: sg::Image,
        bloom_output: sg::Image,
        mip_chain: &MipChain,
        width: i32,
        height: i32,
    ) -> Self {
        // Create extract texture (same size as input)
        let extract_texture = sg::make_image(&sg::ImageDesc {
            label: c"bloom_extract_texture".as_ptr(),
            usage: sg::ImageUsage {
                color_attachment: true,
                ..Default::default()
            },
            width,
            height,
            pixel_format: Self::FORMAT,
            sample_count: 1,
            ..Default::default()
        });

        // Extract bindings
        let mut extract_bindings = sg::Bindings::default();
        extract_bindings.vertex_buffers[0] = mip_chain.vertex_buffer;
        extract_bindings.views[hdr_bloom_extract::VIEW_TEX] = make_texture_view(hdr_output);
        extract_bindings.samplers[hdr_bloom_extract::SMP_SAMP] = mip_chain.sampler;

        // Extract attachments
        let mut extract_colors: [sg::View; 8] = Default::default();
        extract_colors[0] = make_color_attachment_view(extract_texture);
        let extract_attachments = sg::Attachments {
            colors: extract_colors,
            ..Default::default()
        };

        // Create extract pipeline
        let extract_pip = sg::make_pipeline(&sg::PipelineDesc {
            label: c"bloom_extract".as_ptr(),
            shader: sg::make_shader(&hdr_bloom_extract::hdrBloomExtract_shader_desc(
                sg::query_backend(),
            )),
            layout: {
                let mut layout = sg::VertexLayoutState::default();
                layout.buffers[0].stride = std::mem::size_of::<[f32; 4]>() as i32;
                layout.attrs[hdr_bloom_extract::ATTR_HDRBLOOMEXTRACT_POSITION] =
                    sg::VertexAttrState {
                        buffer_index: 0,
                        format: sg::VertexFormat::Float2,
                        ..Default::default()
                    };
                layout.attrs[hdr_bloom_extract::ATTR_HDRBLOOMEXTRACT_TEXCOORD0] =
                    sg::VertexAttrState {
                        buffer_index: 0,
                        offset: 8,
                        format: sg::VertexFormat::Float2,
                        ..Default::default()
                    };
                layout
            },
            face_winding: sg::FaceWinding::Cw,
            depth: sg::DepthState {
                pixel_format: sg::PixelFormat::None,
                ..Default::default()
            },
            colors: {
                let mut colors: [sg::ColorTargetState; sg::MAX_COLOR_ATTACHMENTS] =
                    Default::default();
                colors[0].pixel_format = Self::FORMAT;
                colors
            },
            color_count: 1,
            ..Default::default()
        });

        // Create mip chain pass wiring extract_texture → chain → bloom_output
        let mip_pass = mip_chain.create_pass(extract_texture, bloom_output);

        Self {
            extract_texture,
            extract_pip,
            extract_bindings,
            extract_attachments,
            mip_pass,
        }
    }

    pub fn render(&self, mip_chain: &MipChain) {
        // Extract pass - extract bright pixels from HDR texture
        {
            let mut colors: [sg::ColorAttachmentAction; sg::MAX_COLOR_ATTACHMENTS] =
                Default::default();
            colors[0] = sg::ColorAttachmentAction {
                load_action: sg::LoadAction::Clear,
                clear_value: sg::Color {
                    r: 0.0,
                    g: 0.0,
                    b: 0.0,
                    a: 1.0,
                },
                ..Default::default()
            };

            sg::begin_pass(&sg::Pass {
                label: c"bloom_extract".as_ptr(),
                attachments: self.extract_attachments,
                action: sg::PassAction {
                    colors,
                    ..Default::default()
                },
                ..Default::default()
            });

            sg::apply_pipeline(self.extract_pip);
            sg::apply_bindings(&self.extract_bindings);

            let params = hdr_bloom_extract::FsParams {
                BrightnessThreshold: Self::BRIGHTNESS_THRESHOLD,
                _pad_4: [0; 12],
            };
            sg::apply_uniforms(
                hdr_bloom_extract::UB_FS_PARAMS,
                &sg::value_as_range(&params),
            );

            sg::draw(0, 6, 1);
            sg::end_pass();
        }

        // Downsample through mip chain
        mip_chain.render_downsample(&self.mip_pass);

        // Upsample back through mip chain
        mip_chain.render_upsample(&self.mip_pass, Self::FILTER_RADIUS);
    }
}
