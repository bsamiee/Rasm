#![feature(default_field_values, nonpoison_mutex, sync_nonpoison)]

use std::io;

use tempfile::TempDir;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn directory() -> io::Result<TempDir> { tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod errors;
mod export;
mod logs;
mod metrics;
mod process;
mod propagation;
mod rotation;
