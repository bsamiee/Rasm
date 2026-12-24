fn main() {
    println!("cargo::rerun-if-changed=build.rs");
    #[cfg(target_os = "macos")]
    println!("cargo::rustc-link-arg-tests=-Wl,-no_warn_eh_frame_too_large");
}
