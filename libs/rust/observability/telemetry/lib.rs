#![feature(deref_patterns)]
#![cfg_attr(any(feature = "metrics", feature = "rotation"), feature(integer_casts))]
#![cfg_attr(feature = "rotation", feature(default_field_values, const_result_trait_fn, const_trait_impl))]
#![cfg_attr(any(feature = "export", feature = "logs", feature = "metrics", feature = "rotation"), feature(error_reporter))]
#![cfg_attr(feature = "logs", feature(error_generic_member_access))]
#![cfg_attr(any(feature = "export", feature = "logs", feature = "metrics"), feature(nonpoison_mutex, sync_nonpoison))]
#![cfg_attr(feature = "export", feature(oneshot_channel))]
#![cfg_attr(all(feature = "metrics", unix), feature(array_try_map))]
#![cfg_attr(feature = "process", feature(lock_value_accessors, panic_update_hook, trait_alias, try_blocks_heterogeneous))]

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "export")]
mod errors;
pub mod events;
#[cfg(feature = "export")]
pub mod export;
#[cfg(feature = "logs")]
pub mod logs;
#[cfg(feature = "metrics")]
pub mod metrics;
#[cfg(feature = "process")]
pub mod process;
pub mod propagation;
#[cfg(feature = "rotation")]
pub mod rotation;
pub mod spans;

// --- [EXPORTS] -------------------------------------------------------------------------

#[cfg(feature = "export")]
pub use errors::ObservabilityError;
