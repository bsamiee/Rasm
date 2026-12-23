#![feature(default_field_values, deref_patterns, error_reporter, lock_value_accessors, nonpoison_mutex, sync_nonpoison)]

use std::io;
use std::process::ExitCode;

use nonempty_collections::NEVec;
use rasm_telemetry::process::Program;
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;

use self::command::Cli;
use self::daemon::Daemon;

// --- [MODULES] -------------------------------------------------------------------------

mod command;
mod daemon;
mod proxy;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> ExitCode {
    rasm_cli::command::run(
        Program { scopes: Vec::from([env!("CARGO_CRATE_NAME"), rasm_mcp::telemetry::TARGET, rasm_cli::process::TARGET].map(|scope| (scope, None))), .. },
        io::stderr,
        Identity::new(),
        |_: &Cli| Builder::new_current_thread(),
        async |invocation, signals| Daemon::run(invocation, signals).await.map_err(NEVec::new),
    )
}
