#![feature(const_trait_impl, default_field_values, error_reporter, explicit_tail_calls, integer_casts, normalize_lexically, once_cell_try, type_changing_struct_update)]
#![expect(incomplete_features, reason = "explicit_tail_calls lowers `become` through the incomplete tail-call backend")]

use std::process::ExitCode;

use clap::Parser as _;
use tokio::runtime::Builder;

use crate::cli::{Cli, Command};
use crate::errors::{AppError, EXIT_TOOL_FAILURE};
use crate::output::Output;
use crate::paths::Paths;
use crate::transport::TransferError;

macro_rules! namespaced {
    ($($name:expr),+) => {
        concat!(env!("CARGO_PKG_NAME"), ".", $($name),+)
    };
}

// --- [MODULES] -------------------------------------------------------------------------

mod account;
mod base;
mod cli;
mod commands;
mod config;
mod errors;
mod output;
mod paths;
mod pool;
mod project;
mod provider;
mod runner;
mod runs;
mod signals;
mod state;
mod stream;
mod sync;
mod system;
mod telemetry;
mod transport;

// --- [VALUES] --------------------------------------------------------------------------

const SERVICE: &str = env!("CARGO_PKG_NAME");

// --- [TYPES] ---------------------------------------------------------------------------

struct Context {
    paths: Paths,
    out: Output,
}

impl Context {
    fn within<T>(out: Output, paths: Paths, work: impl FnOnce(&Self) -> Result<T, AppError>) -> Result<T, AppError> {
        let executor = Builder::new_multi_thread().worker_threads(1).enable_all().build().map_err(TransferError::io("starting the async executor"))?;
        let result = {
            let _scope = executor.enter();
            work(&Self { paths, out })
        };
        executor.shutdown_background();
        result
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> ExitCode {
    let (out, result) = match commands::route::linked() {
        Some(result) => (Output::Text, result),
        None => {
            let Cli { json, command } = Cli::parse();
            let out = match (json, &command) {
                (false, _) => Output::Text,
                (true, Command::Run(_) | Command::Serve(_)) => Output::Frames,
                (true, Command::Start | Command::Fetch(_) | Command::Status | Command::Release | Command::Rm(_) | Command::Helper { .. }) => Output::Json,
            };
            let result = Paths::from_env().map_err(AppError::from).and_then(|paths| Context::within(out, paths, |context| commands::dispatch(context, command)));
            (out, result)
        }
    };
    ExitCode::from(result.unwrap_or_else(|error| {
        out.error(&error);
        EXIT_TOOL_FAILURE
    }))
}
