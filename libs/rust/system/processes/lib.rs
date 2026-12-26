#![cfg_attr(all(unix, feature = "signals"), feature(const_trait_impl))]
#![cfg_attr(any(feature = "streams", feature = "supervision"), feature(error_reporter))]
#![cfg_attr(any(feature = "streams", feature = "supervision", all(unix, feature = "signals")), feature(integer_casts))]
#![cfg_attr(feature = "identity", feature(once_cell_try))]
#![cfg_attr(feature = "streams", feature(deref_patterns))]
#![cfg_attr(feature = "supervision", feature(try_blocks_heterogeneous))]
#![cfg_attr(all(unix, feature = "supervision"), feature(exit_status_error))]

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "supervision")]
pub mod environment;
#[cfg(any(unix, feature = "identity"))]
pub mod executable;
mod execution;
#[cfg(all(feature = "supervision", any(target_vendor = "apple", target_os = "linux", windows)))]
mod exit;
#[cfg(feature = "supervision")]
mod group;
#[cfg(feature = "identity")]
pub mod identity;
#[cfg(feature = "signals")]
pub mod signals;
#[cfg(feature = "stdio")]
pub mod stdio;
#[cfg(feature = "streams")]
pub mod streams;

// --- [VALUES] --------------------------------------------------------------------------

pub const TARGET: &str = module_path!();

// --- [EXPORTS] -------------------------------------------------------------------------

#[cfg(feature = "supervision")]
pub use execution::ProgramError;
pub use execution::{blocking, output_with_input};
#[cfg(feature = "capture")]
pub use execution::{capture, capture_async, drive};
#[cfg(all(feature = "supervision", any(target_vendor = "apple", target_os = "linux", windows)))]
pub use exit::exited;
#[cfg(feature = "supervision")]
pub use group::Group;
