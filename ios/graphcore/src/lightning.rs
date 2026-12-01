//! Lightning bolt rendering for dataflow animation
//!
//! Renders animated lightning bolts connecting data flow slots using instanced line segments.

use sokol::gfx as sg;

use crate::hdr::Hdr;
use crate::math::{Float2, Float4, float2, float4};
use crate::shaders::lightning;

/// Unit quad vertices for line segment rendering
/// x: 0 = start, 1 = end (along segment)
/// y: -0.5 = left, 0.5 = right (across segment)
const LINE_VERTICES: [f32; 12] = [
    // Triangle 1
    0.0, -0.5, // start-left
    1.0, -0.5, // end-left
    0.0, 0.5, // start-right
    // Triangle 2
    0.0, 0.5, // start-right
    1.0, -0.5, // end-left
    1.0, 0.5, // end-right
];

/// Maximum number of lightning segments that can be rendered
pub const MAX_SEGMENTS: usize = 4096;

/// A single segment of a lightning bolt
#[repr(C)]
#[derive(Clone, Copy)]
pub struct LightningSegment {
    /// Start position in pixels
    pub start: Float2,
    /// End position in pixels
    pub end: Float2,
    /// Color (RGBA) - HDR values for bloom
    pub color: Float4,
    /// Line width in pixels
    pub width: f32,
    /// Dissolve progress (0.0 = fully visible, 1.0 = fully dissolved)
    pub dissolve: f32,
    /// Noise offset for dissolve pattern (unique per segment)
    pub noise_offset: Float2,
}

impl Default for LightningSegment {
    fn default() -> Self {
        Self {
            start: float2(0.0, 0.0),
            end: float2(100.0, 100.0),
            color: float4(0.4, 0.8, 1.0, 1.0),
            width: 3.0,
            dissolve: 0.0,
            noise_offset: float2(0.0, 0.0),
        }
    }
}

impl LightningSegment {
    pub fn new(start: Float2, end: Float2, color: Float4, width: f32) -> Self {
        Self {
            start,
            end,
            color,
            width,
            dissolve: 0.0,
            noise_offset: float2(0.0, 0.0),
        }
    }

    pub fn with_dissolve(mut self, dissolve: f32) -> Self {
        self.dissolve = dissolve;
        self
    }

    pub fn with_noise_offset(mut self, offset: Float2) -> Self {
        self.noise_offset = offset;
        self
    }
}

/// Helper to create a view for a color attachment
fn make_color_attachment_view(image: sg::Image) -> sg::View {
    sg::make_view(&sg::ViewDesc {
        color_attachment: sg::ImageViewDesc {
            image,
            ..Default::default()
        },
        ..Default::default()
    })
}

/// Renderer for lightning bolts using instanced line segments
pub struct LightningRenderer {
    /// Vertex buffer containing the line quad
    vertex_buffer: sg::Buffer,
    /// Instance buffer containing per-segment data
    instance_buffer: sg::Buffer,
    /// Rendering pipeline
    pipeline: sg::Pipeline,
    /// Bindings for rendering
    bindings: sg::Bindings,
    /// Attachments for rendering to HDR texture
    attachments: sg::Attachments,
    /// Current list of segments to render
    segments: Vec<LightningSegment>,
    /// Screen dimensions for the uniform
    screen_size: Float2,
}

impl LightningRenderer {
    /// Create a new LightningRenderer with MRT: renders to hdr_texture (visual) and distortion_raw (distortion mask)
    pub fn new(hdr_texture: sg::Image, distortion_raw: sg::Image, width: f32, height: f32) -> Self {
        // Create vertex buffer (static, contains line quad)
        let vertex_buffer = sg::make_buffer(&sg::BufferDesc {
            label: c"lightning_vertex_buffer".as_ptr(),
            usage: sg::BufferUsage {
                immutable: true,
                ..Default::default()
            },
            data: sg::slice_as_range(&LINE_VERTICES),
            size: std::mem::size_of_val(&LINE_VERTICES),
            ..Default::default()
        });

        // Create instance buffer (dynamic, updated each frame)
        let instance_buffer = sg::make_buffer(&sg::BufferDesc {
            label: c"lightning_instance_buffer".as_ptr(),
            usage: sg::BufferUsage {
                stream_update: true,
                ..Default::default()
            },
            size: std::mem::size_of::<LightningSegment>() * MAX_SEGMENTS,
            ..Default::default()
        });

        // Create pipeline
        let pipeline = sg::make_pipeline(&sg::PipelineDesc {
            label: c"lightning_pipeline".as_ptr(),
            shader: sg::make_shader(&lightning::lightning_shader_desc(sg::query_backend())),
            layout: {
                let mut layout = sg::VertexLayoutState::default();

                // Buffer 0: Vertex data (per-vertex)
                layout.buffers[0].stride = std::mem::size_of::<[f32; 2]>() as i32;
                layout.buffers[0].step_func = sg::VertexStep::PerVertex;

                // Buffer 1: Instance data (per-instance)
                layout.buffers[1].stride = std::mem::size_of::<LightningSegment>() as i32;
                layout.buffers[1].step_func = sg::VertexStep::PerInstance;

                // Vertex attributes
                layout.attrs[lightning::ATTR_LIGHTNING_POSITION] = sg::VertexAttrState {
                    buffer_index: 0,
                    offset: 0,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };

                // Instance attributes
                // start: Float2 at offset 0
                layout.attrs[lightning::ATTR_LIGHTNING_INST_START] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 0,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };
                // end: Float2 at offset 8
                layout.attrs[lightning::ATTR_LIGHTNING_INST_END] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 8,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };
                // color: Float4 at offset 16
                layout.attrs[lightning::ATTR_LIGHTNING_INST_COLOR] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 16,
                    format: sg::VertexFormat::Float4,
                    ..Default::default()
                };
                // width: float at offset 32
                layout.attrs[lightning::ATTR_LIGHTNING_INST_WIDTH] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 32,
                    format: sg::VertexFormat::Float,
                    ..Default::default()
                };
                // dissolve: float at offset 36
                layout.attrs[lightning::ATTR_LIGHTNING_INST_DISSOLVE] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 36,
                    format: sg::VertexFormat::Float,
                    ..Default::default()
                };
                // noise_offset: Float2 at offset 40
                layout.attrs[lightning::ATTR_LIGHTNING_INST_NOISE_OFF] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 40,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };

                layout
            },
            // Enable alpha blending for smooth edges (both MRT targets)
            colors: {
                let mut colors: [sg::ColorTargetState; sg::MAX_COLOR_ATTACHMENTS] =
                    Default::default();
                let blend = sg::BlendState {
                    enabled: true,
                    src_factor_rgb: sg::BlendFactor::SrcAlpha,
                    dst_factor_rgb: sg::BlendFactor::OneMinusSrcAlpha,
                    src_factor_alpha: sg::BlendFactor::One,
                    dst_factor_alpha: sg::BlendFactor::OneMinusSrcAlpha,
                    ..Default::default()
                };
                colors[0] = sg::ColorTargetState {
                    pixel_format: Hdr::FORMAT,
                    blend,
                    ..Default::default()
                };
                // Distortion raw target (same format, same blending)
                colors[1] = sg::ColorTargetState {
                    pixel_format: Hdr::FORMAT,
                    blend,
                    ..Default::default()
                };
                colors
            },
            color_count: 2,
            depth: sg::DepthState {
                pixel_format: sg::PixelFormat::None,
                ..Default::default()
            },
            ..Default::default()
        });

        // Create bindings
        let mut bindings = sg::Bindings::default();
        bindings.vertex_buffers[0] = vertex_buffer;
        bindings.vertex_buffers[1] = instance_buffer;

        // Create attachments for MRT rendering: hdr_texture + distortion_raw
        let mut colors: [sg::View; 8] = Default::default();
        colors[0] = make_color_attachment_view(hdr_texture);
        colors[1] = make_color_attachment_view(distortion_raw);
        let attachments = sg::Attachments {
            colors,
            ..Default::default()
        };

        Self {
            vertex_buffer,
            instance_buffer,
            pipeline,
            bindings,
            attachments,
            segments: Vec::with_capacity(MAX_SEGMENTS),
            screen_size: float2(width, height),
        }
    }

    /// Get the attachments for use with begin_pass
    pub fn attachments(&self) -> sg::Attachments {
        self.attachments
    }

    /// Update screen size (call when window resizes)
    pub fn set_screen_size(&mut self, width: f32, height: f32) {
        self.screen_size = float2(width, height);
    }

    /// Clear all segments
    pub fn clear(&mut self) {
        self.segments.clear();
    }

    /// Add a segment to render
    pub fn add_segment(&mut self, segment: LightningSegment) {
        if self.segments.len() < MAX_SEGMENTS {
            self.segments.push(segment);
        }
    }

    /// Add multiple segments
    pub fn add_segments(&mut self, segments: &[LightningSegment]) {
        for segment in segments {
            self.add_segment(*segment);
        }
    }

    /// Set all segments at once (replaces existing)
    pub fn set_segments(&mut self, segments: Vec<LightningSegment>) {
        self.segments = segments;
        if self.segments.len() > MAX_SEGMENTS {
            self.segments.truncate(MAX_SEGMENTS);
        }
    }

    /// Get the current segments
    pub fn segments(&self) -> &[LightningSegment] {
        &self.segments
    }

    /// Check if there are any segments to render
    pub fn is_empty(&self) -> bool {
        self.segments.is_empty()
    }

    /// Render all lightning segments
    /// This should be called within an active render pass targeting the HDR texture
    pub fn render(&self, time: f32) {
        if self.segments.is_empty() {
            return;
        }

        // Update instance buffer with current segments
        sg::update_buffer(
            self.instance_buffer,
            &sg::slice_as_range(self.segments.as_slice()),
        );

        // Apply pipeline and bindings
        sg::apply_pipeline(self.pipeline);
        sg::apply_bindings(&self.bindings);

        // Apply uniforms
        let params = lightning::VsParams {
            screen_size: [self.screen_size.x, self.screen_size.y],
            iTime: time,
            _pad: 0.0,
        };
        sg::apply_uniforms(lightning::UB_VS_PARAMS, &sg::value_as_range(&params));

        // Draw all instances (6 vertices per quad, N instances)
        sg::draw(0, 6, self.segments.len());
    }
}
