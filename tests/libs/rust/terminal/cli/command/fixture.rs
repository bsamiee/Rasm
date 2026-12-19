#![feature(default_field_values)]

use std::io;
use std::process::ExitCode;

use clap::Parser;
use futures::StreamExt as _;
use futures::future::OptionFuture;
use nonempty_collections::NEVec;
use rasm_cli::command::{Artifact, Folder, Invocation, InvocationError, Operation};
use rasm_cli::settings::Layers;
use rasm_telemetry::process::{Program, Variable};
use serde_json::json;
use tokio::io::AsyncWriteExt as _;
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() -> ExitCode {
    let variables = |rows: Vec<(std::ffi::OsString, std::ffi::OsString)>| rows.into_iter().map(|(name, value)| (name.into_string().ok(), value.into_string().ok())).collect::<Vec<_>>();
    rasm_cli::command::run(
        Program { scopes: vec![], .. },
        io::stderr,
        Identity::new(),
        |_: &Arguments| Builder::new_current_thread(),
        async move |Invocation { args, folders, settings, export, .. }, mut signals| {
            let rendered = json!({
                "required": args.required,
                "tags": args.tag,
                "layers": args.layers.settings,
                "settings": variables(settings),
                "export": variables(export),
                "log": folders[Folder::Output(Artifact::Log)].as_ref(),
                "image": folders[Folder::Output(Artifact::Image)].as_ref(),
                "cache": folders[Folder::Cache].as_ref(),
                "state": folders[Folder::State].as_ref(),
                "runtime": folders[Folder::Runtime].as_ref(),
            });
            let mut stdout = tokio::io::stdout();
            stdout.write_all(format!("{rendered}\n").as_bytes()).await.map_err(InvocationError::from)?;
            OptionFuture::from(args.wait.then(async || {
                stdout.flush().await?;
                signals.next().await.ok_or_else(|| InvocationError::Io { operation: Operation::Signal, source: io::ErrorKind::UnexpectedEof.into() })?;
                stdout.write_all(b"shutdown\n").await.map_err(InvocationError::from)
            }))
            .await
            .transpose()?;
            Ok::<_, NEVec<InvocationError>>(())
        },
    )
}
