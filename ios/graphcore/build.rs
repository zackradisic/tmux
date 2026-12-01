// Shaders: sokol-shdc turns each src/shaders/*.glsl into a Rust module next
// to it, for all three Metal flavours at once (sokol picks one at run time
// from sg::query_backend()), so one generation serves macOS, iOS and the
// simulator. The generated files are kept in the repo: a machine without
// sokol-shdc still builds.
use std::path::{Path, PathBuf};
use std::process::Command;

const SHADERS: &[&str] = &[
    "agent_node",
    "card",
    "flame",
    "lightning",
    "blob",
    "edge",
    "bloom_downsample",
    "bloom_upsample",
    "hdr_bloom_extract",
    "hdr_bloom",
];

fn shdc() -> Option<PathBuf> {
    println!("cargo:rerun-if-env-changed=SOKOL_SHDC");
    if let Ok(path) = std::env::var("SOKOL_SHDC") {
        return Some(PathBuf::from(path));
    }
    if let Some(found) = std::env::var_os("PATH").and_then(|paths| {
        std::env::split_paths(&paths).map(|dir| dir.join("sokol-shdc")).find(|p| p.is_file())
    }) {
        return Some(found);
    }
    let home = std::env::var("HOME").ok()?;
    let fallback = Path::new(&home).join("Code/sokol-tools-bin/bin/osx_arm64/sokol-shdc");
    fallback.is_file().then_some(fallback)
}

fn main() {
    let tool = shdc();
    for name in SHADERS {
        let input = format!("src/shaders/{name}.glsl");
        let output = format!("src/shaders/{name}.rs");
        println!("cargo:rerun-if-changed={input}");
        let stale = match (std::fs::metadata(&input), std::fs::metadata(&output)) {
            (Ok(i), Ok(o)) => i.modified().unwrap() > o.modified().unwrap(),
            _ => true,
        };
        if !stale {
            continue;
        }
        let Some(tool) = &tool else {
            panic!("{input} changed and sokol-shdc was not found (set SOKOL_SHDC)");
        };
        let status = Command::new(tool)
            .args(["-i", &input, "-o", &output, "-l", "metal_macos:metal_ios:metal_sim",
                   "-f", "sokol_rust", "--reflection"])
            .status()
            .expect("run sokol-shdc");
        assert!(status.success(), "sokol-shdc failed for {input}");
    }
}
