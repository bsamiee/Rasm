#![feature(array_try_map, deref_patterns, link_arg_attribute)]

// --- [MODULES] -------------------------------------------------------------------------

mod compile;
mod diagrams;
mod errors;
mod export;
mod fixture;
mod query;
mod world;

// --- [LINKING] -------------------------------------------------------------------------

#[cfg(target_os = "macos")]
#[link(name = "-Wl,-no_warn_eh_frame_too_large", kind = "link-arg", modifiers = "+verbatim")]
unsafe extern "C" {}
