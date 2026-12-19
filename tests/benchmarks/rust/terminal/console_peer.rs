#![feature(default_field_values)]

use std::io;
use std::process::ExitCode;

use clap::Parser;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use rasm_cli::console::OutputError;
use serde::Serialize;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LABELS: [&str; 4] = ["梁", "سطح", "עמוד", "床,\"slab\""];

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Parser)]
struct Arguments;

#[derive(Serialize)]
struct Dimension {
    height: usize,
    unit: &'static str,
}

#[derive(Serialize)]
struct Record {
    id: usize,
    label: &'static str,
    dimension: Dimension,
}

impl Record {
    const fn new(id: usize) -> Self { Self { id, label: LABELS[id % LABELS.len()], dimension: Dimension { height: 100 + id % 997, unit: "mm" } } }
}

// --- [ERRORS] --------------------------------------------------------------------------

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

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() -> ExitCode {
    rasm_cli::console::run(
        rasm_telemetry::process::Program { scopes: vec![(env!("CARGO_CRATE_NAME"), None)], .. },
        Identity::new(),
        |_: &Arguments| Builder::new_current_thread(),
        async |_| {
            Ok(stream::unfold(BufReader::new(tokio::io::stdin()).lines(), async |mut requests| requests.next_line().await.transpose().map(|request| (request, requests)))
                .map(|request| {
                    request
                        .and_then(|count| count.trim().parse::<usize>().map_err(io::Error::other))
                        .map(|count| stream::iter((0..count).map(Record::new).map(Ok::<_, Refusal>)))
                        .map_err(Refusal::Request)
                })
                .try_flatten())
        },
    )
}
