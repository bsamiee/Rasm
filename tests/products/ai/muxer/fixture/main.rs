#![feature(default_field_values, error_reporter)]

use std::io;
use std::process::ExitCode;

use nonempty_collections::NEVec;
use rasm_cli::command::{Invocation, InvocationError};
use rasm_telemetry::process::Program;
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;

use self::tools::Arguments;

// --- [MODULES] -------------------------------------------------------------------------

mod tools;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> ExitCode {
    rasm_cli::command::run(
        Program { scopes: vec![(env!("CARGO_CRATE_NAME"), None)], .. },
        io::stderr,
        Identity::new(),
        |_: &Arguments| Builder::new_current_thread(),
        async |Invocation { args, .. }, signals| Ok::<_, NEVec<InvocationError>>(args.serve(signals).await),
    )
}
