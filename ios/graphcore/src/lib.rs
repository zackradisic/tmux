//! z3's agent graph: simulation + renderer behind a small C ABI (ffi.rs,
//! include/graphcore.h). Reused from ~/Code/optimizing-compilers: the force
//! simulation, math, edges, bloom, mip chain and HDR composite; new here:
//! the agent node shader, cluster blobs, the graph model and camera.
#![allow(clippy::too_many_arguments, dead_code)]

pub mod blob;
pub mod cards;
pub mod bloom;
pub mod edges;
pub mod ffi;
pub mod flames;
pub mod force_graph;
pub mod graph;
pub mod hdr;
pub mod lightning;
pub mod math;
pub mod mip_chain;
pub mod nodes;
pub mod render;
pub mod sparks;
#[allow(non_snake_case)]
pub mod shaders;
