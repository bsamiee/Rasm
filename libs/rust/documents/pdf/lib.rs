#![feature(array_try_map, const_result_trait_fn, const_trait_impl, default_field_values, deref_patterns, error_reporter, float_conversions, integer_casts, mut_restriction, try_blocks_heterogeneous)]

// --- [COMPOSITION] ---------------------------------------------------------------------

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
pub mod proofs;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use document::Document;
pub use errors::{PdfError, Refusal, Subject};
