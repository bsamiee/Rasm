#![feature(default_field_values, integer_casts, lazy_cell_into_inner)]
#![cfg_attr(target_os = "linux", feature(array_try_map))]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod case;
mod errors;
mod instructions;
mod output;
mod qos;
mod report;
mod timing;

#[cfg(target_os = "linux")]
mod perf;
#[cfg(target_os = "macos")]
mod rusage;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use case::{Case, Held, Id, Label, Size, Threads};
pub use errors::{BenchError, Refuse, Refused, must};
pub use output::{decoded, digest};
pub use report::{counters, smoke};
pub use timing::timing;
