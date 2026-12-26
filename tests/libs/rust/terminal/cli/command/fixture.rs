#![feature(default_field_values)]

use std::io;
use std::process::ExitCode;

use clap::Parser;
use futures::StreamExt as _;
use futures::future::OptionFuture;
use futures::stream::BoxStream;
use nonempty_collections::NEVec;
use rasm_cli::command::{Artifact, Folder, Invocation, InvocationError, Operation};
use rasm_cli::settings::Layers;
use rasm_cli_tests::invocation::Report;
use rasm_processes::signals::Signal;
use rasm_telemetry::process::{Program, Variable};
use tokio::io::AsyncWriteExt as _;
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(name = "cli-fixture", about = "Report effective CLI invocation.", long_about = "Report effective CLI invocation and observe shutdown signals.")]
struct Arguments {
    #[arg(long)]
    required: String,
    #[arg(long, add = Variable::Prefixed)]
    tag: Vec<String>,
    #[command(flatten)]
    layers: Layers,
    #[arg(long)]
    wait: bool,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn report(Invocation { args, mut folders, settings, export, .. }: Invocation<Arguments>, mut signals: BoxStream<'static, Signal>) -> Result<(), NEVec<InvocationError>> {
    let mut encoded = serde_json::to_vec(&Report {
        required: args.required,
        tags: args.tag,
        layers: args.layers.settings,
        settings: Report::variables(settings),
        export: Report::variables(export),
        log: folders[Folder::Output(Artifact::Log)].take(),
        image: folders[Folder::Output(Artifact::Image)].take(),
        cache: folders[Folder::Cache].take(),
        state: folders[Folder::State].take(),
        runtime: folders[Folder::Runtime].take(),
    })
    .map_err(|error| InvocationError::from(io::Error::other(error)))?;

    encoded.push(b'\n');
    let mut stdout = tokio::io::stdout();
    stdout.write_all(&encoded).await.map_err(InvocationError::from)?;
    stdout.flush().await.map_err(InvocationError::from)?;

    OptionFuture::from(args.wait.then(async || {
        signals.next().await.ok_or_else(|| InvocationError::Io { operation: Operation::Signal, source: io::ErrorKind::UnexpectedEof.into() })?;
        stdout.write_all(b"shutdown\n").await?;
        stdout.flush().await.map_err(InvocationError::from)
    }))
    .await
    .transpose()?;
    Ok(())
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> ExitCode { rasm_cli::command::run(Program { scopes: vec![], .. }, io::stderr, Identity::new(), |_| Builder::new_current_thread(), report) }
