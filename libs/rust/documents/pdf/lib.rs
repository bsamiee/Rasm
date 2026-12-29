#![feature(array_try_map, default_field_values, deref_patterns, error_reporter, float_conversions, gen_blocks, integer_casts, mut_restriction, once_cell_try, option_get_or_try_insert_with, try_entry)]

// --- [MODULES] -------------------------------------------------------------------------

pub mod accessibility;
pub mod attachments;
pub mod authoring;
pub mod conformance;
mod document;
pub mod editing;
mod errors;
pub mod extraction;
pub mod layers;
pub mod measurement;
pub mod metadata;
pub mod navigation;
mod objects;
pub mod placement;
pub mod prepress;
pub mod proofs;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use document::{Document, Scope, frame};
pub use errors::{PageError, PdfError, Refusal, Subject};
