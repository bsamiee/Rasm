#![feature(array_try_map, const_trait_impl, default_field_values, deref_patterns, float_conversions, integer_casts, mut_restriction, type_changing_struct_update)]

// --- [MODULES] -------------------------------------------------------------------------

pub mod climate;
pub mod comfort;
mod completion;
pub mod design;
pub mod epw;
mod errors;
pub mod gridded;
mod series;
pub mod sky;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::{HourDefect, Malformed, Record, Refusal, WeatherError};
pub use series::{Ceiling, Hour, Hours};
