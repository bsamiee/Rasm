#![feature(
    array_try_map,
    default_field_values,
    deref_patterns,
    error_reporter,
    exhaustive_patterns,
    float_conversions,
    integer_casts,
    mut_restriction,
    nonpoison_mutex,
    nonpoison_rwlock,
    nonzero_strict_ops,
    once_cell_try,
    sync_nonpoison,
    try_blocks_heterogeneous,
    type_changing_struct_update
)]
#![cfg_attr(feature = "http", feature(error_iter))]

// --- [MODULES] -------------------------------------------------------------------------

pub mod compilation;
pub mod diagnostics;
#[cfg(feature = "diagrams")]
pub mod diagrams;
mod document;
mod errors;
pub mod export;
pub mod figures;
pub mod files;
pub mod fonts;
#[cfg(feature = "ide")]
pub mod ide;
pub mod layout;
mod project;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use document::{Document, Match};
pub use errors::TypstError;
pub use files::sources::{Dependency, FileChange, Sources};
pub use project::Project;
pub use project::editor::{Change, Editor};
#[cfg(feature = "stream")]
pub use project::records::Delivery;
