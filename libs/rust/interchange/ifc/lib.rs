#![feature(default_field_values, deref_patterns, float_conversions, integer_cast_extras, macro_attr, mut_restriction, type_changing_struct_update)]
#![cfg_attr(feature = "geometry", feature(vec_into_chunks))]

// --- [MODULES] -------------------------------------------------------------------------

pub mod alignment;
pub mod composition;
pub mod edits;
mod errors;
#[cfg(feature = "geometry")]
pub mod geometry;
pub mod imports;
mod layer;
mod model;
mod path;
pub mod schemas;
pub mod spatial;
mod value;
#[cfg(feature = "bcf")]
pub mod viewpoints;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::{Fault, IfcError, Refusal};
pub use layer::{Header, IfcxVersion, Import, Layer, Node};
pub use model::{Composed, Model};
pub use path::{Name, Path};
pub use value::{Quantity, QuantityKind, Value};
