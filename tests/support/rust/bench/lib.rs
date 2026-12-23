#![feature(default_field_values, lazy_cell_into_inner)]
#![cfg_attr(target_os = "linux", feature(array_try_map))]

// --- [MODULES] -------------------------------------------------------------------------

mod case;
mod errors;
mod id;
mod instructions;
mod output;
#[cfg(target_os = "linux")]
mod perf;
mod qos;
mod report;
#[cfg(target_os = "macos")]
mod rusage;
mod timing;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use case::{Case, Held, Threads};
pub use errors::{BenchError, Refuse, Refused, must};
pub use id::{Id, Label, Size};
pub use output::{decoded, digest};
pub use report::counters;
pub use timing::timing;
