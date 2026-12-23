#![feature(float_conversions, integer_casts)]

// --- [MODULES] -------------------------------------------------------------------------

pub mod cells;
mod errors;
pub mod evaluation;
pub mod reading;
pub mod templates;
pub mod writing;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::WorkbooksError;
