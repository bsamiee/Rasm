#![feature(default_field_values)]

use std::process::ExitCode;

use clap::{Parser, ValueEnum};
use futures::stream;
use serde::Serialize;
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, ValueEnum)]
enum Corpus {
    Ascii,
    Unicode,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Parser)]
struct Arguments {
    #[arg(long)]
    count: usize,
    #[arg(long, value_enum)]
    corpus: Corpus,
}

#[derive(Serialize)]
struct Detail {
    height: usize,
    unit: &'static str,
}

#[derive(Serialize)]
struct Record {
    id: usize,
    label: &'static str,
    dimension: Detail,
}

impl Record {
    fn new(corpus: Corpus, id: usize) -> Self {
        Self {
            id,
            label: match corpus {
                Corpus::Ascii => ["beam", "roof", "column", "slab"][id % 4],
                Corpus::Unicode => ["梁", "سطح", "עמוד", "床,\"slab\""][id % 4],
            },
            dimension: Detail { height: 100 + id % 997, unit: "mm" },
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() -> ExitCode {
    rasm_console::run(
        rasm_telemetry::process::Program { scopes: vec![(env!("CARGO_CRATE_NAME"), None)], .. },
        Identity::new(),
        |_| Builder::new_current_thread(),
        async |invocation| {
            let Arguments { count, corpus } = invocation.args;
            Ok(stream::iter((0..count).map(move |index| Ok::<_, rasm_console::OutputError>(Record::new(corpus, index)))))
        },
    )
}
