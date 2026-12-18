#![feature(default_field_values, integer_casts, lazy_cell_into_inner)]
#![cfg_attr(target_os = "linux", feature(array_try_map))]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod case;
mod counters;
mod decode;
mod digest;
mod error;
mod instructions;
mod qos;
mod report;
mod smoke;
mod timing;

#[cfg(target_os = "linux")]
mod perf;
#[cfg(target_os = "macos")]
mod rusage;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use case::{Case, Held, Id, Label, Refuse, Refused, Size, Threads};
pub use counters::counters;
pub use decode::decoded;
pub use digest::digest;
pub use error::{BenchError, must};
#[cfg(target_os = "linux")]
use perf::Counters;
#[cfg(target_os = "macos")]
use rusage::Counters;
pub use smoke::smoke;
pub use timing::timing;
