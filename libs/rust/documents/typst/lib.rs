#![feature(default_field_values, error_reporter, float_conversions, integer_casts, mut_restriction, nonpoison_mutex, nonpoison_rwlock, nonzero_strict_ops, once_cell_try, sync_nonpoison, try_blocks_heterogeneous, type_changing_struct_update)]
#![cfg_attr(feature = "http", feature(error_iter))]

// --- [MODULES] -------------------------------------------------------------------------

pub mod compilation;
pub mod diagnostics;
#[cfg(feature = "diagrams")]
pub mod diagrams;
mod document;
mod errors;
pub mod export;
pub mod files;
pub mod fonts;
#[cfg(feature = "ide")]
pub mod ide;
mod project;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use document::{Document, Match};
pub use errors::TypstError;
pub use project::Project;
pub use project::editor::Editor;
pub use project::sources::Sources;
