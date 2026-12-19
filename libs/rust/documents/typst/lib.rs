#![feature(error_iter, error_reporter, explicit_tail_calls, float_conversions, nonzero_strict_ops, once_cell_try, try_blocks_heterogeneous)]
#![expect(incomplete_features, reason = "explicit_tail_calls lowers `become` through the incomplete tail-call backend")]

pub mod compilation;
pub mod diagnostics;
pub mod diagrams;
mod errors;
pub mod export;
pub mod files;
pub mod fonts;
mod project;

pub use errors::TypstError;
pub use project::Project;
