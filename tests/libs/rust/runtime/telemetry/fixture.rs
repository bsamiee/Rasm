#![feature(default_field_values)]

use std::io;
use std::process::ExitCode;

use camino::Utf8PathBuf;
use clap::{CommandFactory as _, Parser};
use nonempty_collections::NEVec;
use rasm_telemetry::process::{Options, Program};
use tracing_subscriber::filter::LevelFilter;
use tracing_subscriber::layer::Identity;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Parser)]
#[command(name = "telemetry-fixture", version = "1.2.3")]
struct Fixture {
    #[command(flatten)]
    options: Options,
    #[arg(long)]
    folder: Option<Utf8PathBuf>,
    #[arg(long)]
    panic_after_start: bool,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    #[expect(clippy::panic, reason = "fixture intentionally panics when --panic-after-start is passed to test panic logging")]
    fn trigger_panic() -> ! { panic!("fixture panic") }
    let Fixture { options, folder, panic_after_start } = Fixture::parse();
    let program = Program { scopes: vec![("fixture", None), ("fixed", Some(LevelFilter::ERROR))], .. };
    let worked = options
        .instrumented(&Fixture::command(), program, folder, io::stderr, Identity::new(), async |filter, parent| -> Result<(), NEVec<io::Error>> {
            tracing::info!(target: "fixture", "visible before reload");
            tracing::debug!(target: "fixture", "debug before reload");
            tracing::info!(target: "external", "external info");
            tracing::warn!(target: "external", "external warning");
            tracing::warn!(target: "fixed", "fixed warning");
            tracing::error!(target: "fixed", "fixed error");
            filter.reload(LevelFilter::DEBUG).map_err(|error| NEVec::new(io::Error::other(error)))?;
            tracing::debug!(target: "fixture", "visible after reload");
            tracing::info!(target: "fixture", level = %filter.level(), "reported filter");
            let _guard = parent.attach();
            let span = tracing::info_span!(target: "fixture", "request");
            if panic_after_start {
                trigger_panic();
            }
            span.in_scope(|| tracing::info!(target: "fixture", "inside request"));
            Ok(())
        })
        .await;
    match worked {
        Ok(()) => ExitCode::SUCCESS,
        Err(_) => ExitCode::FAILURE,
    }
}
