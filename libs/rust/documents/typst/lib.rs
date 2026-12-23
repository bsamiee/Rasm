#![feature(error_iter, error_reporter, explicit_tail_calls, float_conversions, nonzero_strict_ops, try_blocks_heterogeneous)]
#![expect(incomplete_features, reason = "explicit_tail_calls lowers `become` through the incomplete tail-call backend")]

// --- [MODULES] -------------------------------------------------------------------------

pub mod compilation;
pub mod diagnostics;
pub mod diagrams;
mod errors;
pub mod export;
pub mod files;
pub mod fonts;
mod project;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::TypstError;
pub use project::Project;
