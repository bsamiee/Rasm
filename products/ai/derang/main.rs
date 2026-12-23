#![feature(const_trait_impl, default_field_values, deref_patterns, error_reporter, integer_casts, iter_order_by, lock_value_accessors, nonpoison_mutex, sync_nonpoison, type_changing_struct_update)]

use std::io;
use std::process::ExitCode;

use camino::{Utf8Path, Utf8PathBuf};
use clap::Parser;
use futures::{FutureExt as _, StreamExt as _};
use nonempty_collections::NEVec;
use rasm_mcp::Hub;
use rasm_mcp::errors::StdioError;
use rasm_mcp::routing::Settings;
use rasm_telemetry::process::Program;
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;

use crate::tools::Derang;

// --- [MODULES] -------------------------------------------------------------------------

mod adapter;
mod dap;
mod errors;
mod session;
mod tools;
mod uxp;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about, version)]
struct Arguments {
    #[arg(long, default_value = ".", value_parser = |given: &str| Utf8Path::new(given).canonicalize_utf8(), value_hint = clap::ValueHint::DirPath)]
    #[arg(help = "Folder whose project environment resolves adapters")]
    folder: Utf8PathBuf,
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> ExitCode {
    rasm_cli::command::run(
        Program { scopes: Vec::from([env!("CARGO_CRATE_NAME"), rasm_mcp::telemetry::TARGET].map(|scope| (scope, None))), .. },
        io::stderr,
        Identity::new(),
        |_: &Arguments| Builder::new_current_thread(),
        async |rasm_cli::command::Invocation { args: Arguments { folder }, .. }, mut signals| {
            let instructions = "program takes the index shown by read threads and defaults to the program that stopped; thread defaults to its stopped thread";
            let settings = Settings { instructions: Some(instructions.to_owned()), always_load: true, .. };
            let hub = Hub::routed(rasm_mcp::implementation!(), settings, async |routers| Derang::build(&routers, folder)).await.map_err(StdioError::from).map_err(NEVec::new)?;
            hub.stdio(signals.next().map(drop)).await.map_err(NEVec::new)
        },
    )
}
