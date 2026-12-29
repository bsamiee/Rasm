#![feature(default_field_values, integer_casts, nonpoison_mutex, sync_nonpoison)]

use std::io;

use tempfile::TempDir;

// --- [MODULES] -------------------------------------------------------------------------

mod errors;
mod export;
mod logs;
mod metrics;
mod process;
mod propagation;
mod rotation;

// --- [FIXTURES] ------------------------------------------------------------------------

fn directory() -> io::Result<TempDir> { tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")) }
