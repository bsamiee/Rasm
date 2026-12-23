#![feature(const_trait_impl, default_field_values, deref_patterns)]
#![cfg_attr(feature = "drawing", feature(const_result_trait_fn, f128, float_conversions, float_mul_add_relaxed))]

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "drawing")]
mod authoring;
#[cfg(feature = "drawing")]
mod curves;
mod errors;
mod formats;
#[cfg(feature = "drawing")]
pub mod layouts;
#[cfg(feature = "drawing")]
mod projection;
#[cfg(feature = "drawing")]
mod splines;
#[cfg(feature = "drawing")]
mod text;
mod units;

// --- [EXPORTS] -------------------------------------------------------------------------

#[cfg(feature = "drawing")]
pub use authoring::Authoring;
pub use errors::{CadError, Operation};
#[cfg(feature = "drawing")]
pub use errors::{Refusal, Subject};
pub use formats::{Format, Reading};
#[cfg(feature = "drawing")]
pub use projection::Projection;
pub use units::{Measurement, Unit};
