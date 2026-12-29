#![feature(default_field_values, error_reporter, macro_derive)]

// --- [MODULES] -------------------------------------------------------------------------

pub mod columns;
mod errors;
mod records;
pub mod storage;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use arrow::datatypes::{Field, Schema, SchemaRef};
pub use errors::RecordError;
pub use records::Record;
