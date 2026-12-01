// sokol_gfx (Metal) and sokol_log, compiled as Objective-C for macOS, iOS
// and the iOS simulator alike: the target comes from TARGET, not cfg!.
fn main() {
    let target = std::env::var("TARGET").unwrap();
    let mut build = cc::Build::new();
    build
        .include("src/c")
        .define("IMPL", None)
        .define("SOKOL_METAL", None)
        .flag("-x")
        .flag("objective-c")
        .flag("-fobjc-arc")
        .flag_if_supported("-Wno-unused-parameter")
        .flag_if_supported("-Wno-missing-field-initializers")
        .flag_if_supported("-Wno-deprecated-declarations")
        .opt_level(2);
    if std::env::var("PROFILE").as_deref() == Ok("release") {
        build.define("NDEBUG", None);
    }
    for file in ["src/c/sokol_gfx.c", "src/c/sokol_log.c"] {
        println!("cargo:rerun-if-changed={file}");
        build.file(file);
    }
    println!("cargo:rerun-if-changed=src/c/sokol_gfx.h");
    build.compile("sokol-gfx");
    if target.contains("apple") {
        println!("cargo:rustc-link-lib=framework=Metal");
        println!("cargo:rustc-link-lib=framework=QuartzCore");
        println!("cargo:rustc-link-lib=framework=Foundation");
    }
}
