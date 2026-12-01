//! Working agents' flames (graphcore): cards.rs's instanced quad renderer
//! (itself optimizing-compilers' nodes.rs) with flame.glsl and additive
//! blending, drawn after the edges and before the nodes.

use sokol::gfx as sg;

use crate::hdr::Hdr;
use crate::math::{Float2, Float4, float2};
use crate::shaders::flame;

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

/// One flame.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Flame {
    /// The flame's base (anchor), pixels
    pub pos: Float2,
    /// Width and height, pixels
    pub size: Float2,
    /// rgb tint; a = 0 tinted ramp, 1 fire palette
    pub tint: Float4,
    /// x seed, y intensity, z depth below the anchor (fraction of height), w unused
    pub params: Float4,
}

/// Renderer for nodes using instanced rounded rectangles
pub struct FlameRenderer {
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
    nodes: Vec<Flame>,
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

impl FlameRenderer {
    /// Create a new NodeRenderer
    pub fn new(hdr_texture: sg::Image, width: f32, height: f32) -> Self {
        // Create vertex buffer (static, contains unit quad)
        let vertex_buffer = sg::make_buffer(&sg::BufferDesc {
            label: c"flame_vertex_buffer".as_ptr(),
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
            label: c"flame_instance_buffer".as_ptr(),
            usage: sg::BufferUsage {
                stream_update: true,
                ..Default::default()
            },
            size: std::mem::size_of::<Flame>() * MAX_NODES,
            ..Default::default()
        });

        // Create pipeline
        let pipeline = sg::make_pipeline(&sg::PipelineDesc {
            label: c"flame_pipeline".as_ptr(),
            shader: sg::make_shader(&flame::flame_shader_desc(sg::query_backend())),
            layout: {
                let mut layout = sg::VertexLayoutState::default();

                // Buffer 0: Vertex data (per-vertex)
                layout.buffers[0].stride = std::mem::size_of::<[f32; 2]>() as i32;
                layout.buffers[0].step_func = sg::VertexStep::PerVertex;

                // Buffer 1: Instance data (per-instance)
                layout.buffers[1].stride = std::mem::size_of::<Flame>() as i32;
                layout.buffers[1].step_func = sg::VertexStep::PerInstance;

                // Vertex attributes
                layout.attrs[flame::ATTR_FLAME_POSITION] = sg::VertexAttrState {
                    buffer_index: 0,
                    offset: 0,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };
                layout.attrs[flame::ATTR_FLAME_INST_POS] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 0,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };
                layout.attrs[flame::ATTR_FLAME_INST_SIZE] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 8,
                    format: sg::VertexFormat::Float2,
                    ..Default::default()
                };
                layout.attrs[flame::ATTR_FLAME_INST_TINT] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 16,
                    format: sg::VertexFormat::Float4,
                    ..Default::default()
                };
                layout.attrs[flame::ATTR_FLAME_INST_PARAMS] = sg::VertexAttrState {
                    buffer_index: 1,
                    offset: 32,
                    format: sg::VertexFormat::Float4,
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
                        // Additive: fire adds light, never darkens.
                        src_factor_rgb: sg::BlendFactor::One,
                        dst_factor_rgb: sg::BlendFactor::One,
                        src_factor_alpha: sg::BlendFactor::Zero,
                        dst_factor_alpha: sg::BlendFactor::One,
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
    pub fn add_node(&mut self, node: Flame) {
        if self.nodes.len() < MAX_NODES {
            self.nodes.push(node);
        }
    }

    /// Add multiple nodes
    pub fn add_nodes(&mut self, nodes: &[Flame]) {
        for node in nodes {
            self.add_node(*node);
        }
    }

    /// Get the current nodes (for modification)
    pub fn nodes_mut(&mut self) -> &mut Vec<Flame> {
        &mut self.nodes
    }

    /// Get the current nodes
    pub fn nodes(&self) -> &[Flame] {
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
    pub fn render_scaled(&self, _scale: f32) {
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
        let params = flame::VsParams {
            screen_size: [self.screen_size.x, self.screen_size.y],
            iTime: self.time,
            _pad: 0.0,
        };
        sg::apply_uniforms(flame::UB_VS_PARAMS, &sg::value_as_range(&params));

        // Draw all instances (6 vertices per quad, N instances)
        sg::draw(0, 6, self.nodes.len());
    }
}
