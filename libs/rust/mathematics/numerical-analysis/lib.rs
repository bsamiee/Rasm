#![feature(const_convert, const_trait_impl, control_flow_into_value, default_field_values, deref_patterns, float_minimum_maximum, integer_casts, mut_restriction)]

use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [MODULES] -------------------------------------------------------------------------

pub mod errors;
mod observations;
pub mod prediction;
pub mod quadrature;
pub mod regression;
pub mod roots;
pub mod scattered;
pub mod splines;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::AnalysisError;
pub use observations::Observations;
pub use prediction::Prediction;

// --- [VALUES] --------------------------------------------------------------------------

const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, almost::F64_TOLERANCE);
