#![feature(array_try_map, default_field_values, deref_patterns, error_reporter, float_conversions, integer_casts, mut_restriction, once_cell_try)]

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
#[cfg(feature = "office")]
mod office;
pub mod placement;
pub mod prepress;
pub mod proofs;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use document::{Document, Scope, frame};
pub use errors::{PageError, PdfError, Refusal, Subject};
