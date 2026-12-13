#![feature(default_field_values, error_reporter)]

use core::time::Duration;
use std::error::Report;
use std::io;
use std::process::ExitCode;

use clap::Parser;
use futures::{FutureExt as _, StreamExt as _};
use jiff::fmt::friendly::SpanParser;
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_cli::{CommandError, Invocation};
use rasm_telemetry::process::Program;
use rmcp::ServiceExt as _;
use tokio::runtime::Builder;
use tokio::time;
use tracing_subscriber::layer::Identity;

use self::tools::{Fixture, Speaks};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about = "Stdio MCP server with settable protocol versions, start failure, progress, input requests, and time past end of input")]
struct Arguments {
    #[arg(long, value_name = "STATUS", num_args = 0..=1, default_missing_value = "7", help = "Exit with STATUS, 7 when omitted, before serving, after one event on standard error")]
    fail_start: Option<u8>,
    #[arg(long, value_enum, default_value_t, help = "Protocol versions the server answers")]
    speaks: Speaks,
    #[arg(long, value_name = "DURATION", default_value = "0s", value_parser = |text: &str| SpanParser::new().parse_unsigned_duration(text))]
    #[arg(help = "Time the server keeps running after standard input ends")]
    linger: Duration,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod tools;

fn main() -> ExitCode {
    rasm_cli::run(
        Program { scopes: vec![(env!("CARGO_CRATE_NAME"), None)], .. },
        io::stderr,
        Identity::new(),
        |_: &Arguments| Builder::new_current_thread(),
        async |Invocation { args: Arguments { fail_start, speaks, linger }, .. }, mut signals| match fail_start {
            Some(status) => {
                tracing::error!(status, "fixture refuses to start");
                Ok::<_, NEVec<CommandError>>(ExitCode::from(status))
            }
            None => match Fixture::new(speaks).serve(rmcp::transport::stdio()).await {
                Err(error) => {
                    tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), "fixture handshake failed");
                    Ok(ExitCode::from(4))
                }
                Ok(running) => Ok(tokio::select! {
                    _ = signals.next() => ExitCode::SUCCESS,
                    () = running.waiting().then(|_| time::sleep(linger)) => ExitCode::SUCCESS,
                }),
            },
        },
    )
}
