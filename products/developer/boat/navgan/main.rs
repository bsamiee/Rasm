#![feature(default_field_values, error_reporter, explicit_tail_calls, mut_restriction, normalize_lexically, once_cell_try, type_changing_struct_update)]
#![expect(incomplete_features, reason = "explicit_tail_calls lowers `become` through the incomplete tail-call backend")]

use std::process::ExitCode;

use clap::Parser as _;
use tokio::runtime::Builder;

use crate::cli::{Cli, Command, Task};
use crate::errors::{AppError, EXIT_TOOL_FAILURE};
use crate::output::Output;
use crate::paths::Paths;
use crate::transport::TransferError;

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

const SERVICE: &str = "boatparty";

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

    fn dispatch(&self, command: Command) -> Result<u8, AppError> {
        match command {
            Command::Start => commands::start::run(self),
            Command::Run(args) => commands::run::run(self, &args),
            Command::Serve(args) => commands::serve::run(self, args),
            Command::Fetch(args) => commands::fetch::run(self, &args),
            Command::Status => commands::status::run(self),
            Command::Release => commands::rm::release(self),
            Command::Rm(args) => commands::rm::run(self, &args),
            Command::Helper { task: Task::Base { project } } => commands::base::refresh::run(self, &project),
            Command::Helper { task: Task::Supply { project } } => commands::supply(self, &project),
        }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> ExitCode {
    match commands::route::Linked::called() {
        Some(link) => link.run(),
        None => {
            let Cli { json, command } = Cli::parse();
            let out = Output { json, frames: matches!(command, Command::Run(_) | Command::Serve(_)) };
            ExitCode::from(Paths::from_env().map_err(AppError::from).and_then(|paths| Context::within(out, paths, |context| context.dispatch(command))).unwrap_or_else(|error| {
                out.error(&error);
                EXIT_TOOL_FAILURE
            }))
        }
    }
}
