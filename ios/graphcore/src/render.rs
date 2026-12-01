//! The frame: everything optimizing-compilers' gui_main.rs `frame()` did
//! that the graph needs, without sokol_app. Passes, in order:
//!
//! 1. cluster blobs into a quarter-resolution field (blob.rs), then that
//!    field composited onto the HDR texture, cleared to the background;
//! 2. edges (EdgeRenderer, MRT: HDR + the distortion mask it writes);
//! 3. agent discs (NodeRenderer) or cards (CardRenderer) on top, then
//!    spark streaks (LightningRenderer);
//! 4. bloom (extract, mip chain down and up);
//! 5. HDR + bloom composited into the app's drawable.
//!
//! Render targets are sized to the drawable; a size change rebuilds the
//! whole sokol state (`sg::shutdown` + `sg::setup`), since the copied
//! renderers own their images and views and have no destroy path.

use sokol::gfx as sg;

use crate::blob::{Blob, BlobRenderer};
use crate::bloom::Bloom;
use crate::cards::{Card, CardRenderer};
use crate::flames::{Flame, FlameRenderer};
use crate::lightning::{LightningRenderer, LightningSegment};
use crate::edges::{Edge, EdgeRenderer};
use crate::hdr::Hdr;
use crate::mip_chain::MipChain;
use crate::nodes::{Node, NodeRenderer};

/// What one frame draws, in drawable pixels (y down).
#[derive(Default)]
pub struct Scene {
    pub blobs: Vec<Blob>,
    pub edges: Vec<Edge>,
    pub nodes: Vec<Node>,
    /// Cards style: rounded rectangles, drawn in the node pass.
    pub cards: Vec<Card>,
    /// Working agents' flames, additive, under the nodes and cards.
    pub flames: Vec<Flame>,
    /// Particle streaks (sparks.rs), drawn after the nodes.
    pub sparks: Vec<LightningSegment>,
    pub time: f32,
    pub background: [f32; 4],
}

/// sokol_gfx is one global context: the renderer that set it up last.
static CURRENT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static NEXT_ID: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

pub struct Renderer {
    id: u64,
    device: *const core::ffi::c_void,
    width: i32,
    height: i32,
    targets: Option<Targets>,
}

struct Targets {
    blobs: BlobRenderer,
    edges: EdgeRenderer,
    nodes: NodeRenderer,
    cards: CardRenderer,
    flames: FlameRenderer,
    sparks: LightningRenderer,
    node_attachments: sg::Attachments,
    mip_chain: MipChain,
    bloom: Bloom,
    hdr: Hdr,
}

fn setup(device: *const core::ffi::c_void) {
    let mut environment = sg::Environment::default();
    environment.defaults.color_format = Hdr::SURFACE_FORMAT;
    environment.defaults.depth_format = sg::PixelFormat::None;
    environment.defaults.sample_count = 1;
    environment.metal.device = device;
    sg::setup(&sg::Desc {
        environment,
        logger: sg::Logger { func: Some(sokol::log::slog_func), ..Default::default() },
        ..Default::default()
    });
}

fn color_target(width: i32, height: i32, label: &'static core::ffi::CStr) -> sg::Image {
    sg::make_image(&sg::ImageDesc {
        label: label.as_ptr(),
        usage: sg::ImageUsage { color_attachment: true, ..Default::default() },
        width,
        height,
        pixel_format: Hdr::FORMAT,
        sample_count: 1,
        ..Default::default()
    })
}

impl Targets {
    fn new(width: i32, height: i32) -> Self {
        let hdr_texture = color_target(width, height, c"hdr-texture");
        let bloom_texture = color_target(width, height, c"bloom-texture");
        let distortion_raw = color_target(width, height, c"distortion-raw");
        let mip_chain = MipChain::new(width, height, Bloom::NUMBER_OF_MIPS, Bloom::FORMAT);
        let bloom = Bloom::new(hdr_texture, bloom_texture, &mip_chain, width, height);
        let hdr = Hdr::new(hdr_texture, bloom_texture);
        let nodes = NodeRenderer::new(hdr_texture, width as f32, height as f32);
        let edges = EdgeRenderer::new(hdr_texture, distortion_raw, width as f32, height as f32);
        let blobs = BlobRenderer::new(hdr_texture, width, height);
        let cards = CardRenderer::new(hdr_texture, width as f32, height as f32);
        let flames = FlameRenderer::new(hdr_texture, width as f32, height as f32);
        let sparks = LightningRenderer::new(hdr_texture, distortion_raw, width as f32, height as f32);
        let mut colors: [sg::View; 8] = Default::default();
        colors[0] = sg::make_view(&sg::ViewDesc {
            color_attachment: sg::ImageViewDesc { image: hdr_texture, ..Default::default() },
            ..Default::default()
        });
        let node_attachments = sg::Attachments { colors, ..Default::default() };
        Self { blobs, edges, nodes, cards, flames, sparks, node_attachments, mip_chain, bloom, hdr }
    }
}

fn action(load: bool, clear: [f32; 4], count: usize) -> sg::PassAction {
    let mut colors: [sg::ColorAttachmentAction; sg::MAX_COLOR_ATTACHMENTS] = Default::default();
    for color in colors.iter_mut().take(count) {
        *color = sg::ColorAttachmentAction {
            load_action: if load { sg::LoadAction::Load } else { sg::LoadAction::Clear },
            clear_value: sg::Color { r: clear[0], g: clear[1], b: clear[2], a: clear[3] },
            ..Default::default()
        };
    }
    sg::PassAction { colors, ..Default::default() }
}

impl Renderer {
    pub fn new(device: *const core::ffi::c_void) -> Self {
        let id = NEXT_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        Self { id, device, width: 0, height: 0, targets: None }
    }

    /// Draw `scene` into a CAMetalDrawable of `width` x `height` pixels.
    /// sokol presents the drawable and commits in `sg::commit`.
    pub fn render(&mut self, scene: &mut Scene, drawable: *const core::ffi::c_void, width: i32, height: i32) {
        if width <= 0 || height <= 0 || drawable.is_null() {
            return;
        }
        use std::sync::atomic::Ordering::Relaxed;
        let owner = CURRENT.load(Relaxed) == self.id;
        if !owner || self.targets.is_none() || width != self.width || height != self.height {
            self.targets = None;
            if sg::isvalid() {
                sg::shutdown();
            }
            setup(self.device);
            CURRENT.store(self.id, Relaxed);
            self.width = width;
            self.height = height;
            self.targets = Some(Targets::new(width, height));
        }
        let t = self.targets.as_mut().unwrap();
        let (w, h) = (width as f32, height as f32);

        // 1. blobs, and the HDR texture cleared to the background
        t.blobs.render(&scene.blobs, w, h, scene.background);

        // 2. edges
        t.edges.set_screen_size(w, h);
        t.edges.clear();
        t.edges.add_edges(&scene.edges);
        sg::begin_pass(&sg::Pass {
            label: c"graph_edges".as_ptr(),
            attachments: t.edges.attachments(),
            action: {
                let mut a = action(true, [0.0; 4], 2);
                a.colors[1].load_action = sg::LoadAction::Clear;
                a
            },
            ..Default::default()
        });
        t.edges.render(scene.time);
        sg::end_pass();

        // 3. nodes
        t.nodes.set_screen_size(w, h);
        t.nodes.set_time(scene.time);
        t.nodes.clear();
        t.nodes.add_nodes(&scene.nodes);
        sg::begin_pass(&sg::Pass {
            label: c"graph_nodes".as_ptr(),
            attachments: t.node_attachments,
            action: action(true, [0.0; 4], 1),
            ..Default::default()
        });
        t.flames.set_screen_size(w, h);
        t.flames.set_time(scene.time);
        t.flames.clear();
        t.flames.add_nodes(&scene.flames);
        t.flames.render();
        t.nodes.render();
        t.cards.set_screen_size(w, h);
        t.cards.set_time(scene.time);
        t.cards.clear();
        t.cards.add_nodes(&scene.cards);
        t.cards.render();
        sg::end_pass();

        // 3b. sparks (the original's LightningRenderer, MRT like the edges)
        if !scene.sparks.is_empty() {
            t.sparks.set_screen_size(w, h);
            t.sparks.set_segments(std::mem::take(&mut scene.sparks));
            sg::begin_pass(&sg::Pass {
                label: c"graph_sparks".as_ptr(),
                attachments: t.sparks.attachments(),
                action: action(true, [0.0; 4], 2),
                ..Default::default()
            });
            t.sparks.render(scene.time);
            sg::end_pass();
        }

        // 4. bloom, 5. composite
        t.bloom.render(&t.mip_chain);
        let mut swapchain = sg::Swapchain::default();
        swapchain.width = width;
        swapchain.height = height;
        swapchain.sample_count = 1;
        swapchain.color_format = Hdr::SURFACE_FORMAT;
        swapchain.depth_format = sg::PixelFormat::None;
        swapchain.metal.current_drawable = drawable;
        let bg = scene.background;
        t.hdr.render(swapchain, sg::Color { r: bg[0], g: bg[1], b: bg[2], a: 1.0 });
        sg::commit();
    }
}
