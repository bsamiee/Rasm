#![feature(const_trait_impl, control_flow_into_value, default_field_values, deref_patterns, float_conversions, integer_casts, nonpoison_mutex, sync_nonpoison)]

mod assembly;
pub mod cloud;
pub mod contacts;
mod errors;
pub mod projections;
pub mod rays;
pub mod registration;

pub use assembly::Assembly;
pub use errors::ProximityError;
