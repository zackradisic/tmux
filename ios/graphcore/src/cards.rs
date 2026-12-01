//! Agent cards (graphcore): optimizing-compilers' nodes.rs (basic blocks as
//! instanced rounded rectangles) with two more instance fields, the border
//! colour and width, for card.glsl.

use sokol::gfx as sg;

use crate::hdr::Hdr;
use crate::math::{Float2, Float4, float2, float4};
use crate::shaders::card;

/// Unit quad vertices (two triangles forming a square from -0.5 to 0.5)
const QUAD_VERTICES: [f32; 12] = [
    // Triangle 1
    -0.5, -0.5, // bottom-left
    0.5, -0.5, // bottom-right
    -0.5, 0.5, // top-left
    // Triangle 2
    -0.5, 0.5, // top-left
    0.5, -0.5, // bottom-right
    0.5, 0.5, // top-right
];

/// Maximum number of nodes that can be rendered
pub const MAX_NODES: usize = 4096;

/// A single node (basic block) to be rendered
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Card {
    /// Center position in pixels
    pub pos: Float2,
    /// Size (width, height) in pixels
    pub size: Float2,
    /// Color (RGBA)
    pub color: Float4,
    /// Corner radius in pixels
    pub corner_radius: f32,
    /// Per-instance scale factor (1.0 = normal)
    pub scale: f32,
    /// graphcore: border colour
    pub border: Float4,
    /// graphcore: border width in pixels
    pub border_width: f32,
    /// Padding for alignment
    pub _pad: [f32; 3],
}

impl Default for Card {
    fn default() -> Self {
        Self {
            pos: float2(0.0, 0.0),
            size: float2(100.0, 60.0),
            color: float4(0.2, 0.3, 0.4, 1.0),
            corner_radius: 8.0,
            scale: 1.0,
            border: float4(0.294, 0.294, 0.427, 1.0),
            border_width: 4.0,
            _pad: [0.0; 3],
        }
    }
}

impl Card {
    pub fn new(x: f32, y: f32, width: f32, height: f32, color: Float4, corner_radius: f32) -> Self {
        Self {
            pos: float2(x, y),
            size: float2(width, height),
            color,
            corner_radius,
            scale: 1.0,
            border: float4(0.294, 0.294, 0.427, 1.0),
            border_width: 4.0,
            _pad: [0.0; 3],
        }
    }
}

/// Renderer for nodes using instanced rounded rectangles
pub struct CardRenderer {
    /// Vertex buffer containing the unit quad
    vertex_buffer: sg::Buffer,
    /// Instance buffer containing per-node data
    instance_buffer: sg::Buffer,
    /// Rendering pipeline
    pipeline: sg::Pipeline,
    /// Bindings for rendering
    bindings: sg::Bindings,
    /// Attachments for rendering to HDR texture
    attachments: sg::Attachments,
    /// Current list of nodes to render
    nodes: Vec<Card>,
    /// Screen dimensions for the uniform
    screen_size: Float2,
    /// Time in seconds for shader animations
    time: f32,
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

impl CardRenderer {
    /// Create a new NodeRenderer
    pub fn new(hdr_texture: sg::Image, width: f32, height: f32) -> Self {
        // Create vertex buffer (static, contains unit quad)
        let vertex_buffer = sg::make_buffer(&sg::BufferDesc {
            label: c"card_vertex_buffer".as_ptr(),
            usage: sg::BufferUsage {
                immutable: true,
                ..Default::default()
            },
            data: sg::slice_as_range(&QUAD_VERTICES),
            size: std::mem::size_of_val(&QUAD_VERTICES),
            ..Default::default()
        });

        // Create instance buffer (dynamic, updated each frame)
        let instance_buffer = sg::make_buffer(&sg::BufferDesc {
            label: c"card_instance_buffer".as_ptr(),
            usage: sg::BufferUsage {
                stream_update: true,
                ..Default::default()
            },
            size: std::mem::size_of::<Card>() * MAX_NODES,
            ..Default::default()
        });

        // Create pipeline
        let pipeline = sg::make_pipeline(&sg::PipelineDesc {
            label: c"card_pipeline".as_ptr(),
            shader: sg::make_shader(&card::card_shader_desc(sg::query_backend())),
            layout: {
                let mut layout = sg::VertexLayoutState::default();

                // Buffer 0: Vertex data (per-vertex)
                layout.buffers[0].stride = std::mem::size_of::<[f32; 2]>() as i32;
                layout.buffers[0].step_func = sg::VertexStep::PerVertex;

                // Buffer 1: Instance data (per-instance)
                layout.buffers[1].stride = std::mem::size_of::<Card>() as i32;
                layout.buffers[1].step_func = sg::VertexStep::PerInstance;

                // Vertex attributes
                layout.attrs[card::ATTR_CARD_POSITION] = sg::VertexAttrState {
                    buffer_index: 0,
                    offset: 0,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };

                // Instance attributes
                layout.attrs[card::ATTR_CARD_INST_POS] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 0,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };
                layout.attrs[card::ATTR_CARD_INST_SIZE] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 8,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };
                layout.attrs[card::ATTR_CARD_INST_COLOR] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 16,
                    format: sg::VertexFormat::Float4,
                    ..Default::default()
                };
                layout.attrs[card::ATTR_CARD_INST_RADIUS] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 32,
                    format: sg::VertexFormat::Float,
                    ..Default::default()
                };
                layout.attrs[card::ATTR_CARD_INST_SCALE] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 36,
                    format: sg::VertexFormat::Float,
                    ..Default::default()
                };
                layout.attrs[card::ATTR_CARD_INST_BORDER] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 40,
                    format: sg::VertexFormat::Float4,
                    ..Default::default()
                };
                layout.attrs[card::ATTR_CARD_INST_BORDER_WIDTH] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 56,
                    format: sg::VertexFormat::Float,
                    ..Default::default()
                };

                layout
            },
            // Enable alpha blending for smooth edges
            colors: {
                let mut colors: [sg::ColorTargetState; sg::MAX_COLOR_ATTACHMENTS] =
                    Default::default();
                colors[0] = sg::ColorTargetState {
                    pixel_format: Hdr::FORMAT,
                    blend: sg::BlendState {
                        enabled: true,
                        src_factor_rgb: sg::BlendFactor::SrcAlpha,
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

        // Create attachments for rendering to HDR texture
        let mut colors: [sg::View; 8] = Default::default();
        colors[0] = make_color_attachment_view(hdr_texture);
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
            nodes: Vec::with_capacity(MAX_NODES),
            screen_size: float2(width, height),
            time: 0.0,
        }
    }

    /// Update screen size (call when window resizes)
    pub fn set_screen_size(&mut self, width: f32, height: f32) {
        self.screen_size = float2(width, height);
    }

    /// Set the time uniform for shader animations
    pub fn set_time(&mut self, time: f32) {
        self.time = time;
    }

    /// Clear all nodes
    pub fn clear(&mut self) {
        self.nodes.clear();
    }

    /// Add a node to render
    pub fn add_node(&mut self, node: Card) {
        if self.nodes.len() < MAX_NODES {
            self.nodes.push(node);
        }
    }

    /// Add multiple nodes
    pub fn add_nodes(&mut self, nodes: &[Card]) {
        for node in nodes {
            self.add_node(*node);
        }
    }

    /// Get the current nodes (for modification)
    pub fn nodes_mut(&mut self) -> &mut Vec<Card> {
        &mut self.nodes
    }

    /// Get the current nodes
    pub fn nodes(&self) -> &[Card] {
        &self.nodes
    }

    /// Render all nodes
    /// This should be called within an active render pass targeting the HDR texture
    pub fn render(&self) {
        self.render_scaled(1.0);
    }

    /// Render all nodes with a scale factor applied to positions and sizes.
    /// Use this when rendering to a low-resolution texture for pixelation.
    /// - `scale`: The downscale factor (e.g., 4.0 means 1/4 resolution)
    pub fn render_scaled(&self, scale: f32) {
        if self.nodes.is_empty() {
            return;
        }

        // Update instance buffer with current nodes
        sg::update_buffer(
            self.instance_buffer,
            &sg::slice_as_range(self.nodes.as_slice()),
        );

        // Apply pipeline and bindings
        sg::apply_pipeline(self.pipeline);
        sg::apply_bindings(&self.bindings);

        // Apply uniforms - shader handles the scaling internally
        let params = card::VsParams {
            screen_size: [self.screen_size.x, self.screen_size.y],
            scale,
            iTime: self.time,
        };
        sg::apply_uniforms(card::UB_VS_PARAMS, &sg::value_as_range(&params));

        // Draw all instances (6 vertices per quad, N instances)
        sg::draw(0, 6, self.nodes.len());
    }
}
