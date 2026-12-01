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
use tokio::sync::watch;
use tokio::time;
use tokio_util::io::{ReaderStream, StreamReader};
use tracing_subscriber::layer::Identity;

use self::tools::{Fixture, Speaks};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about = "Stdio MCP server with settable protocol versions, start failure, progress, input requests, unread requests, and time past end of input")]
struct Arguments {
    #[arg(long, help = "Exit with status 7 before serving, after one event on standard error")]
    fail_start: bool,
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
        async |Invocation { args: Arguments { fail_start, speaks, linger }, executable: _, styles: _, folders: _, filter: _, parent: _, settings: _, export: _ }| {
            let mut signals = rasm_cli::signals()?;
            if fail_start {
                tracing::error!("fixture refuses to start");
                return Ok::<_, NEVec<CommandError>>(ExitCode::from(7));
            }
            let (reading, open) = watch::channel(true);
            let (stdin, stdout) = rmcp::transport::stdio();
            let gated = ReaderStream::new(stdin).then(move |chunk| {
                let mut open = open.clone();
                async move {
                    match open.wait_for(|held| *held).await {
                        Ok(_) => chunk,
                        Err(watch::error::RecvError { .. }) => Err(io::ErrorKind::BrokenPipe.into()),
                    }
                }
            });
            let fixture = Fixture::new(speaks, reading);
            let running = match fixture.serve((StreamReader::new(gated.boxed()), stdout)).await {
                Ok(running) => running,
                Err(error) => {
                    tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), "fixture handshake failed");
                    return Ok(ExitCode::from(4));
                }
            };
            Ok(tokio::select! {
                _ = signals.next() => ExitCode::SUCCESS,
                () = running.waiting().then(|_| time::sleep(linger)) => ExitCode::SUCCESS,
            })
        },
    )
}
