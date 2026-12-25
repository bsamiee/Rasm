#![feature(default_field_values)]

use std::io;
use std::process::ExitCode;

use clap::Parser;
use futures::{TryStreamExt as _, stream};
use rasm_bench_terminal::records::Record;
use rasm_cli::console::OutputError;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Parser)]
struct Arguments;

#[derive(Debug, thiserror::Error)]
enum Refusal {
    #[error(transparent)]
    Output(#[from] OutputError),
    #[error("cannot read a record request")]
    Request(#[source] io::Error),
}

impl From<Refusal> for sysexits::ExitCode {
    fn from(value: Refusal) -> Self {
        match value {
            Refusal::Output(output) => output.into(),
            Refusal::Request(source) => source.into(),
        }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> ExitCode {
    rasm_cli::console::run(
        rasm_telemetry::process::Program { scopes: vec![(env!("CARGO_CRATE_NAME"), None)], .. },
        Identity::new(),
        |_: &Arguments| Builder::new_current_thread(),
        async |invocation, output, stop| {
            let records = stream::unfold(BufReader::new(tokio::io::stdin()).lines(), async |mut requests| requests.next_line().await.transpose().map(|request| (request, requests)))
                .map_err(Refusal::Request)
                .and_then(async |request| request.trim().parse::<usize>().map_err(io::Error::other).map_err(Refusal::Request))
                .map_ok(|count| stream::iter((0..count).map(Record::new).map(Ok::<_, Refusal>)))
                .try_flatten();
            output.rows(&invocation.styles, records, stop).await
        },
    )
}
