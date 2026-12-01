//! Cluster blobs (new in graphcore): a metaball field splatted at quarter
//! resolution, then thresholded onto the HDR texture. See blob.glsl.

use sokol::gfx as sg;

use crate::hdr::Hdr;
use crate::math::{Float2, Float4};
use crate::mip_chain::{make_color_attachment_view, make_texture_view};
use crate::shaders::blob;

const QUAD_VERTICES: [f32; 12] = [-0.5, -0.5, 0.5, -0.5, -0.5, 0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5];
pub const MAX_BLOBS: usize = 4096;
/// The field's resolution against the drawable's.
const DOWNSCALE: i32 = 4;

/// One splat: an agent's contribution to its cluster's blob.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Blob {
    pub pos: Float2,
    pub radius: f32,
    pub weight: f32,
    pub color: Float4,
}

pub struct BlobRenderer {
    instance_buffer: sg::Buffer,
    splat_pip: sg::Pipeline,
    splat_bindings: sg::Bindings,
    splat_attachments: sg::Attachments,
    comp_pip: sg::Pipeline,
    comp_bindings: sg::Bindings,
    comp_attachments: sg::Attachments,
}

impl BlobRenderer {
    pub fn new(hdr_texture: sg::Image, width: i32, height: i32) -> Self {
        let field = sg::make_image(&sg::ImageDesc {
            label: c"blob-field".as_ptr(),
            usage: sg::ImageUsage { color_attachment: true, ..Default::default() },
            width: (width / DOWNSCALE).max(1),
            height: (height / DOWNSCALE).max(1),
            pixel_format: Hdr::FORMAT,
            sample_count: 1,
            ..Default::default()
        });
        let vertex_buffer = sg::make_buffer(&sg::BufferDesc {
            usage: sg::BufferUsage { immutable: true, ..Default::default() },
            data: sg::slice_as_range(&QUAD_VERTICES),
            size: std::mem::size_of_val(&QUAD_VERTICES),
            ..Default::default()
        });
        let instance_buffer = sg::make_buffer(&sg::BufferDesc {
            usage: sg::BufferUsage { stream_update: true, ..Default::default() },
            size: std::mem::size_of::<Blob>() * MAX_BLOBS,
            ..Default::default()
        });
        let additive = sg::BlendState {
            enabled: true,
            src_factor_rgb: sg::BlendFactor::One,
            dst_factor_rgb: sg::BlendFactor::One,
            src_factor_alpha: sg::BlendFactor::One,
            dst_factor_alpha: sg::BlendFactor::One,
            ..Default::default()
        };
        let splat_pip = sg::make_pipeline(&sg::PipelineDesc {
            label: c"blob_splat".as_ptr(),
            shader: sg::make_shader(&blob::blob_splat_shader_desc(sg::query_backend())),
            layout: {
                let mut layout = sg::VertexLayoutState::default();
                layout.buffers[0].stride = 8;
                layout.buffers[1].stride = std::mem::size_of::<Blob>() as i32;
                layout.buffers[1].step_func = sg::VertexStep::PerInstance;
                let attr = |buffer_index: i32, offset: i32, format: sg::VertexFormat| sg::VertexAttrState {
                    buffer_index,
                    offset,
                    format,
                    ..Default::default()
                };
                layout.attrs[blob::ATTR_BLOB_SPLAT_POSITION] = attr(0, 0, sg::VertexFormat::Float2);
                layout.attrs[blob::ATTR_BLOB_SPLAT_INST_POS] = attr(1, 0, sg::VertexFormat::Float2);
                layout.attrs[blob::ATTR_BLOB_SPLAT_INST_RADIUS] = attr(1, 8, sg::VertexFormat::Float);
                layout.attrs[blob::ATTR_BLOB_SPLAT_INST_WEIGHT] = attr(1, 12, sg::VertexFormat::Float);
                layout.attrs[blob::ATTR_BLOB_SPLAT_INST_COLOR] = attr(1, 16, sg::VertexFormat::Float4);
                layout
            },
            colors: {
                let mut colors: [sg::ColorTargetState; sg::MAX_COLOR_ATTACHMENTS] = Default::default();
                colors[0] = sg::ColorTargetState { pixel_format: Hdr::FORMAT, blend: additive, ..Default::default() };
                colors
            },
            color_count: 1,
            depth: sg::DepthState { pixel_format: sg::PixelFormat::None, ..Default::default() },
            ..Default::default()
        });
        let mut splat_bindings = sg::Bindings::default();
        splat_bindings.vertex_buffers[0] = vertex_buffer;
        splat_bindings.vertex_buffers[1] = instance_buffer;
        let mut colors: [sg::View; 8] = Default::default();
        colors[0] = make_color_attachment_view(field);
        let splat_attachments = sg::Attachments { colors, ..Default::default() };

        let comp_pip = sg::make_pipeline(&sg::PipelineDesc {
            label: c"blob_composite".as_ptr(),
            shader: sg::make_shader(&blob::blob_composite_shader_desc(sg::query_backend())),
            colors: {
                let mut colors: [sg::ColorTargetState; sg::MAX_COLOR_ATTACHMENTS] = Default::default();
                colors[0] = sg::ColorTargetState {
                    pixel_format: Hdr::FORMAT,
                    blend: sg::BlendState {
                        enabled: true,
                        src_factor_rgb: sg::BlendFactor::One,
                        dst_factor_rgb: sg::BlendFactor::OneMinusSrcAlpha,
                        src_factor_alpha: sg::BlendFactor::One,
                        dst_factor_alpha: sg::BlendFactor::OneMinusSrcAlpha,
                        ..Default::default()
                    },
                    ..Default::default()
                };
                colors
            },
            color_count: 1,
            depth: sg::DepthState { pixel_format: sg::PixelFormat::None, ..Default::default() },
            ..Default::default()
        });
        let sampler = sg::make_sampler(&sg::SamplerDesc {
            min_filter: sg::Filter::Linear,
            mag_filter: sg::Filter::Linear,
            wrap_u: sg::Wrap::ClampToEdge,
            wrap_v: sg::Wrap::ClampToEdge,
            ..Default::default()
        });
        let mut comp_bindings = sg::Bindings::default();
        comp_bindings.views[blob::VIEW_FIELD_TEX] = make_texture_view(field);
        comp_bindings.samplers[blob::SMP_FIELD_SMP] = sampler;
        let mut colors: [sg::View; 8] = Default::default();
        colors[0] = make_color_attachment_view(hdr_texture);
        let comp_attachments = sg::Attachments { colors, ..Default::default() };

        Self { instance_buffer, splat_pip, splat_bindings, splat_attachments, comp_pip, comp_bindings, comp_attachments }
    }

    /// The field pass, then the composite, which also clears the HDR
    /// texture to `background`.
    pub fn render(&self, blobs: &[Blob], width: f32, height: f32, background: [f32; 4]) {
        let clear = |c: [f32; 4]| {
            let mut colors: [sg::ColorAttachmentAction; sg::MAX_COLOR_ATTACHMENTS] = Default::default();
            colors[0] = sg::ColorAttachmentAction {
                load_action: sg::LoadAction::Clear,
                clear_value: sg::Color { r: c[0], g: c[1], b: c[2], a: c[3] },
                ..Default::default()
            };
            sg::PassAction { colors, ..Default::default() }
        };
        let count = blobs.len().min(MAX_BLOBS);
        sg::begin_pass(&sg::Pass {
            label: c"blob_field".as_ptr(),
            attachments: self.splat_attachments,
            action: clear([0.0; 4]),
            ..Default::default()
        });
        if count > 0 {
            sg::update_buffer(self.instance_buffer, &sg::slice_as_range(&blobs[..count]));
            sg::apply_pipeline(self.splat_pip);
            sg::apply_bindings(&self.splat_bindings);
            let params = blob::SplatParams { screen_size: [width, height], _pad_8: [0; 8] };
            sg::apply_uniforms(blob::UB_SPLAT_PARAMS, &sg::value_as_range(&params));
            sg::draw(0, 6, count);
        }
        sg::end_pass();

        sg::begin_pass(&sg::Pass {
            label: c"blob_composite".as_ptr(),
            attachments: self.comp_attachments,
            action: clear(background),
            ..Default::default()
        });
        if count > 0 {
            sg::apply_pipeline(self.comp_pip);
            sg::apply_bindings(&self.comp_bindings);
            let params = blob::CompParams { target_size: [width, height], threshold: 0.55, fill: 0.10 };
            sg::apply_uniforms(blob::UB_COMP_PARAMS, &sg::value_as_range(&params));
            sg::draw(0, 6, 1);
        }
        sg::end_pass();
    }
}
