//! Reusable mip-chain for downsample/upsample effects (bloom, blur, etc.)

use sokol::gfx as sg;

use crate::shaders::{bloom_downsample, bloom_upsample};

/// Fullscreen quad vertex data: [x, y, u, v] for 6 vertices (2 triangles)
pub(crate) const QUAD_VERTEX_INPUT: [f32; 24] = [
    // First triangle
    -1.0, -1.0, 0.0, 1.0, // bottom-left
    1.0, -1.0, 1.0, 1.0, // bottom-right
    -1.0, 1.0, 0.0, 0.0, // top-left
    // Second triangle
    -1.0, 1.0, 0.0, 0.0, // top-left
    1.0, -1.0, 1.0, 1.0, // bottom-right
    1.0, 1.0, 1.0, 0.0, // top-right
];

/// Helper to create a view for a texture (for sampling in shaders)
pub(crate) fn make_texture_view(image: sg::Image) -> sg::View {
    sg::make_view(&sg::ViewDesc {
        texture: sg::TextureViewDesc {
            image,
            ..Default::default()
        },
        ..Default::default()
    })
}

/// Helper to create a view for a color attachment (for rendering to)
pub(crate) fn make_color_attachment_view(image: sg::Image) -> sg::View {
    sg::make_view(&sg::ViewDesc {
        color_attachment: sg::ImageViewDesc {
            image,
            ..Default::default()
        },
        ..Default::default()
    })
}

pub struct MipTexture {
    pub texture: sg::Image,
    pub width: f32,
    pub height: f32,
}

pub struct MipChain {
    pub levels: Vec<MipTexture>,
    pub downsample_pip: sg::Pipeline,
    pub upsample_pip: sg::Pipeline,
    pub vertex_buffer: sg::Buffer,
    pub sampler: sg::Sampler,
}

pub struct MipPassLevel {
    pub downsample_attachments: sg::Attachments,
    pub upsample_attachments: sg::Attachments,
    pub downsample_bindings: sg::Bindings,
    pub upsample_bindings: sg::Bindings,
}

pub struct MipChainPass {
    pub levels: Vec<MipPassLevel>,
}

impl MipChain {
    pub fn new(
        base_width: i32,
        base_height: i32,
        num_mips: usize,
        format: sg::PixelFormat,
    ) -> Self {
        let vertex_buffer = sg::make_buffer(&sg::BufferDesc {
            label: c"mip_chain_vertex_input".as_ptr(),
            usage: sg::BufferUsage {
                immutable: true,
                ..Default::default()
            },
            data: sg::slice_as_range(&QUAD_VERTEX_INPUT),
            size: std::mem::size_of_val(&QUAD_VERTEX_INPUT),
            ..Default::default()
        });

        let sampler = sg::make_sampler(&sg::SamplerDesc {
            label: c"mip_chain_sampler".as_ptr(),
            min_filter: sg::Filter::Linear,
            mag_filter: sg::Filter::Linear,
            wrap_u: sg::Wrap::ClampToEdge,
            wrap_v: sg::Wrap::ClampToEdge,
            ..Default::default()
        });

        // Create mip textures at successively halved resolution
        let mut levels = Vec::with_capacity(num_mips);
        let mut mip_width = base_width / 2;
        let mut mip_height = base_height / 2;

        for _i in 0..num_mips {
            let texture = sg::make_image(&sg::ImageDesc {
                label: c"mip_chain_texture".as_ptr(),
                usage: sg::ImageUsage {
                    color_attachment: true,
                    ..Default::default()
                },
                width: mip_width,
                height: mip_height,
                pixel_format: format,
                sample_count: 1,
                ..Default::default()
            });

            levels.push(MipTexture {
                texture,
                width: mip_width as f32,
                height: mip_height as f32,
            });

            mip_width /= 2;
            mip_height /= 2;
        }

        // Create downsample pipeline
        let downsample_pip = sg::make_pipeline(&sg::PipelineDesc {
            label: c"mip_chain_downsample".as_ptr(),
            shader: sg::make_shader(&bloom_downsample::bloomDownsample_shader_desc(
                sg::query_backend(),
            )),
            layout: {
                let mut layout = sg::VertexLayoutState::default();
                layout.buffers[0].stride = std::mem::size_of::<[f32; 4]>() as i32;
                layout.attrs[bloom_downsample::ATTR_BLOOMDOWNSAMPLE_POSITION] =
                    sg::VertexAttrState {
                        buffer_index: 0,
                        format: sg::VertexFormat::Float2,
                        ..Default::default()
                    };
                layout.attrs[bloom_downsample::ATTR_BLOOMDOWNSAMPLE_TEXCOORD0] =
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
                colors[0].pixel_format = format;
                colors
            },
            color_count: 1,
            ..Default::default()
        });

        // Create upsample pipeline
        let upsample_pip = sg::make_pipeline(&sg::PipelineDesc {
            label: c"mip_chain_upsample".as_ptr(),
            shader: sg::make_shader(&bloom_upsample::bloomUpsample_shader_desc(
                sg::query_backend(),
            )),
            layout: {
                let mut layout = sg::VertexLayoutState::default();
                layout.buffers[0].stride = std::mem::size_of::<[f32; 4]>() as i32;
                layout.attrs[bloom_upsample::ATTR_BLOOMUPSAMPLE_POSITION] = sg::VertexAttrState {
                    buffer_index: 0,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };
                layout.attrs[bloom_upsample::ATTR_BLOOMUPSAMPLE_TEXCOORD0] = sg::VertexAttrState {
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
                colors[0].pixel_format = format;
                colors
            },
            color_count: 1,
            ..Default::default()
        });

        Self {
            levels,
            downsample_pip,
            upsample_pip,
            vertex_buffer,
            sampler,
        }
    }

    /// Create a pass that wires: input_texture → downsample through mip chain → upsample to output_texture
    pub fn create_pass(
        &self,
        input_texture: sg::Image,
        output_texture: sg::Image,
    ) -> MipChainPass {
        let mut levels = Vec::with_capacity(self.levels.len());

        for i in 0..self.levels.len() {
            let mip = &self.levels[i];

            // Downsample reads from input (level 0) or previous mip
            let read_texture = if i == 0 {
                input_texture
            } else {
                self.levels[i - 1].texture
            };

            let mut downsample_bindings = sg::Bindings::default();
            downsample_bindings.vertex_buffers[0] = self.vertex_buffer;
            downsample_bindings.views[bloom_downsample::VIEW_TEX] =
                make_texture_view(read_texture);
            downsample_bindings.samplers[bloom_downsample::SMP_SAMP] = self.sampler;

            let mut upsample_bindings = sg::Bindings::default();
            upsample_bindings.vertex_buffers[0] = self.vertex_buffer;
            upsample_bindings.views[bloom_upsample::VIEW_INPUTIMAGE] =
                make_texture_view(mip.texture);
            upsample_bindings.samplers[bloom_upsample::SMP_SAMP] = self.sampler;

            // Downsample writes to this mip level
            let mut downsample_colors: [sg::View; 8] = Default::default();
            downsample_colors[0] = make_color_attachment_view(mip.texture);
            let downsample_attachments = sg::Attachments {
                colors: downsample_colors,
                ..Default::default()
            };

            // Upsample writes to previous mip (or output for level 0)
            let write_texture = if i == 0 {
                output_texture
            } else {
                self.levels[i - 1].texture
            };
            let mut upsample_colors: [sg::View; 8] = Default::default();
            upsample_colors[0] = make_color_attachment_view(write_texture);
            let upsample_attachments = sg::Attachments {
                colors: upsample_colors,
                ..Default::default()
            };

            levels.push(MipPassLevel {
                downsample_attachments,
                upsample_attachments,
                downsample_bindings,
                upsample_bindings,
            });
        }

        MipChainPass { levels }
    }

    pub fn render_downsample(&self, pass: &MipChainPass) {
        for (i, level) in pass.levels.iter().enumerate() {
            let mip = &self.levels[i];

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
                label: c"mip_chain_downsample".as_ptr(),
                attachments: level.downsample_attachments,
                action: sg::PassAction {
                    colors,
                    ..Default::default()
                },
                ..Default::default()
            });

            sg::apply_pipeline(self.downsample_pip);
            sg::apply_bindings(&level.downsample_bindings);

            let params = bloom_downsample::FsParams {
                ImageRes: [mip.width, mip.height],
                _pad_8: [0; 8],
            };
            sg::apply_uniforms(bloom_downsample::UB_FS_PARAMS, &sg::value_as_range(&params));

            sg::draw(0, 6, 1);
            sg::end_pass();
        }
    }

    pub fn render_upsample(&self, pass: &MipChainPass, filter_radius: f32) {
        for j in 0..pass.levels.len() {
            let i = pass.levels.len() - j - 1;
            let level = &pass.levels[i];
            let mip = &self.levels[i];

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
                label: c"mip_chain_upsample".as_ptr(),
                attachments: level.upsample_attachments,
                action: sg::PassAction {
                    colors,
                    ..Default::default()
                },
                ..Default::default()
            });

            sg::apply_pipeline(self.upsample_pip);
            sg::apply_bindings(&level.upsample_bindings);

            let params = bloom_upsample::FsParams {
                filterRadius: filter_radius,
                _pad_4: [0; 12],
            };
            let params2 = bloom_upsample::FsParams2 {
                resolution: [mip.width, mip.height],
                _pad_8: [0; 8],
            };
            sg::apply_uniforms(bloom_upsample::UB_FS_PARAMS, &sg::value_as_range(&params));
            sg::apply_uniforms(bloom_upsample::UB_FS_PARAMS2, &sg::value_as_range(&params2));

            sg::draw(0, 6, 1);
            sg::end_pass();
        }
    }
}
