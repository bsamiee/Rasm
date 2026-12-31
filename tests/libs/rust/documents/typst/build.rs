// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    println!("cargo::rerun-if-changed=build.rs");
    std::env::var_os("CARGO_CFG_TARGET_OS").is_some_and(|target| target == "macos").then(|| println!("cargo::rustc-link-arg-tests=-Wl,-no_warn_eh_frame_too_large"));
}
