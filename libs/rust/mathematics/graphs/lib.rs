#![feature(deref_patterns, mut_restriction)]
#![cfg_attr(any(feature = "networks", feature = "layout"), feature(cmp_minmax, default_field_values))]
#![cfg_attr(feature = "networks", feature(f128, float_conversions, impl_trait_in_assoc_type, trait_alias))]

// --- [MODULES] -------------------------------------------------------------------------

pub mod dependencies;
#[cfg(feature = "layout")]
pub mod layout;
#[cfg(feature = "networks")]
pub mod networks;
