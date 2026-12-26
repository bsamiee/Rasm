#![feature(control_flow_into_value)]

// --- [MODULES] -------------------------------------------------------------------------

mod document;
mod documents;
mod errors;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use document::{Document, Origin};
pub use documents::Documents;
pub use errors::DocumentError;
