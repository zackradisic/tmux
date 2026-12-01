//! Edge rendering for connecting nodes using instanced lines

use sokol::gfx as sg;

use crate::hdr::Hdr;
use crate::math::{Float2, Float4, float2, float4};
use crate::shaders::edge;

/// Unit quad vertices for line rendering
/// x: 0 = start, 1 = end (along edge)
/// y: -0.5 = left, 0.5 = right (across edge)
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

/// Maximum number of edges that can be rendered
pub const MAX_EDGES: usize = 4096;

/// A single edge connecting two points
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Edge {
    /// Start position in pixels
    pub start: Float2,
    /// End position in pixels
    pub end: Float2,
    /// Color (RGBA)
    pub color: Float4,
    /// Line width in pixels
    pub width: f32,
    /// Absolute time when beam animation starts (-1.0 = inactive)
    pub anim_start: f32,
    /// Padding for alignment
    pub _pad: [f32; 2],
}

impl Default for Edge {
    fn default() -> Self {
        Self {
            start: float2(0.0, 0.0),
            end: float2(100.0, 100.0),
            color: float4(1.0, 1.0, 1.0, 1.0),
            width: 2.0,
            anim_start: -1.0,
            _pad: [0.0; 2],
        }
    }
}

impl Edge {
    pub fn new(start: Float2, end: Float2, color: Float4, width: f32) -> Self {
        Self {
            start,
            end,
            color,
            width,
            anim_start: -1.0,
            _pad: [0.0; 2],
        }
    }

    /// Create an edge between two node centers
    pub fn between_points(x1: f32, y1: f32, x2: f32, y2: f32, color: Float4, width: f32) -> Self {
        Self::new(float2(x1, y1), float2(x2, y2), color, width)
    }

    pub fn with_anim_start(mut self, start_time: f32) -> Self {
        self.anim_start = start_time;
        self
    }
}

/// Renderer for edges using instanced lines
pub struct EdgeRenderer {
    /// Vertex buffer containing the line quad
    vertex_buffer: sg::Buffer,
    /// Instance buffer containing per-edge data
    instance_buffer: sg::Buffer,
    /// Rendering pipeline
    pipeline: sg::Pipeline,
    /// Bindings for rendering
    bindings: sg::Bindings,
    /// Attachments for rendering to HDR texture
    attachments: sg::Attachments,
    /// Current list of edges to render
    edges: Vec<Edge>,
    /// Screen dimensions for the uniform
    screen_size: Float2,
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

impl EdgeRenderer {
    /// Create a new EdgeRenderer with MRT: renders to hdr_texture (visual) and distortion_raw (beam velocity mask)
    pub fn new(hdr_texture: sg::Image, distortion_raw: sg::Image, width: f32, height: f32) -> Self {
        // Create vertex buffer (static, contains line quad)
        let vertex_buffer = sg::make_buffer(&sg::BufferDesc {
            label: c"edge_vertex_buffer".as_ptr(),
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
            label: c"edge_instance_buffer".as_ptr(),
            usage: sg::BufferUsage {
                stream_update: true,
                ..Default::default()
            },
            size: std::mem::size_of::<Edge>() * MAX_EDGES,
            ..Default::default()
        });

        // Create pipeline
        let pipeline = sg::make_pipeline(&sg::PipelineDesc {
            label: c"edge_pipeline".as_ptr(),
            shader: sg::make_shader(&edge::edge_shader_desc(sg::query_backend())),
            layout: {
                let mut layout = sg::VertexLayoutState::default();

                // Buffer 0: Vertex data (per-vertex)
                layout.buffers[0].stride = std::mem::size_of::<[f32; 2]>() as i32;
                layout.buffers[0].step_func = sg::VertexStep::PerVertex;

                // Buffer 1: Instance data (per-instance)
                layout.buffers[1].stride = std::mem::size_of::<Edge>() as i32;
                layout.buffers[1].step_func = sg::VertexStep::PerInstance;

                // Vertex attributes
                layout.attrs[edge::ATTR_EDGE_POSITION] = sg::VertexAttrState {
                    buffer_index: 0,
                    offset: 0,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };

                // Instance attributes
                // start: Float2 at offset 0
                layout.attrs[edge::ATTR_EDGE_INST_START] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 0,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };
                // end: Float2 at offset 8
                layout.attrs[edge::ATTR_EDGE_INST_END] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 8,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };
                // color: Float4 at offset 16
                layout.attrs[edge::ATTR_EDGE_INST_COLOR] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 16,
                    format: sg::VertexFormat::Float4,
                    ..Default::default()
                };
                // width: float at offset 32
                layout.attrs[edge::ATTR_EDGE_INST_WIDTH] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 32,
                    format: sg::VertexFormat::Float,
                    ..Default::default()
                };
                // anim_start: float at offset 36
                layout.attrs[edge::ATTR_EDGE_INST_ANIM_START] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 36,
                    format: sg::VertexFormat::Float,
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
            edges: Vec::with_capacity(MAX_EDGES),
            screen_size: float2(width, height),
        }
    }

    /// Get the MRT attachments (hdr + distortion_raw) for use with begin_pass
    pub fn attachments(&self) -> sg::Attachments {
        self.attachments
    }

    /// Update screen size (call when window resizes)
    pub fn set_screen_size(&mut self, width: f32, height: f32) {
        self.screen_size = float2(width, height);
    }

    /// Clear all edges
    pub fn clear(&mut self) {
        self.edges.clear();
    }

    /// Add an edge to render
    pub fn add_edge(&mut self, edge: Edge) {
        if self.edges.len() < MAX_EDGES {
            self.edges.push(edge);
        }
    }

    /// Add multiple edges
    pub fn add_edges(&mut self, edges: &[Edge]) {
        for edge in edges {
            self.add_edge(*edge);
        }
    }

    /// Get the current edges (for modification)
    pub fn edges_mut(&mut self) -> &mut Vec<Edge> {
        &mut self.edges
    }

    /// Get the current edges
    pub fn edges(&self) -> &[Edge] {
        &self.edges
    }

    /// Render all edges
    /// This should be called within an active render pass targeting the HDR texture
    pub fn render(&self, time: f32) {
        self.render_scaled(1.0, time);
    }

    /// Render all edges with a scale factor applied.
    /// Use this when rendering to a low-resolution texture for pixelation.
    pub fn render_scaled(&self, scale: f32, time: f32) {
        if self.edges.is_empty() {
            return;
        }

        // Update instance buffer with current edges
        sg::update_buffer(
            self.instance_buffer,
            &sg::slice_as_range(self.edges.as_slice()),
        );

        // Apply pipeline and bindings
        sg::apply_pipeline(self.pipeline);
        sg::apply_bindings(&self.bindings);

        // Apply uniforms
        let params = edge::VsParams {
            screen_size: [self.screen_size.x, self.screen_size.y],
            scale,
            iTime: time,
        };
        sg::apply_uniforms(edge::UB_VS_PARAMS, &sg::value_as_range(&params));

        // Draw all instances (6 vertices per quad, N instances)
        sg::draw(0, 6, self.edges.len());
    }
}
