#![feature(cmp_minmax, const_result_trait_fn, const_trait_impl, default_field_values, deref_patterns, float_conversions, impl_trait_in_assoc_type, mut_restriction)]
#![cfg_attr(feature = "views", feature(integer_casts))]

// --- [MODULES] -------------------------------------------------------------------------

pub mod cleanup;
mod coordinates;
mod elements;
mod errors;
pub mod hatches;
pub mod pages;
mod paths;
pub mod regions;
pub mod strokes;
pub mod text;

#[cfg(feature = "views")]
pub mod views;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use coordinates::{Placement, PositiveLength, PositiveLengthError, Resolution, ResolutionError, rebase, transform};
pub use elements::{Cmyk, Color, Content, Element, Side, Target, Visibility};
pub use errors::LineworkError;
pub use paths::{Deflection, DeflectionError, Path};
