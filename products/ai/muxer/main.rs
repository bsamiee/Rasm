#![feature(default_field_values, deref_patterns, error_reporter, lock_value_accessors, mut_restriction, nonpoison_mutex, sync_nonpoison, try_blocks_heterogeneous)]

use std::process::ExitCode;

use rasm_cli::application;

use self::daemon::Daemon;

// --- [MODULES] -------------------------------------------------------------------------

mod command;
mod daemon;
mod proxy;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> ExitCode { application([module_path!(), rasm_mcp::telemetry::TARGET, rasm_processes::TARGET]).run(Daemon::run) }
