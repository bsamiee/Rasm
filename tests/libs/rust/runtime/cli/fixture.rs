#![feature(default_field_values)]

use std::io;
use std::process::ExitCode;

use clap::Parser;
use futures::StreamExt as _;
use futures::future::OptionFuture;
use nonempty_collections::NEVec;
use rasm_cli::{Artifact, CommandError, CommandOperation, DERIVED, Folder, Invocation, Layers};
use rasm_telemetry::process::Program;
use serde_json::json;
use tokio::io::AsyncWriteExt as _;
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(
    name = "cli-fixture",
    about = "Report effective CLI invocation.",
    long_about = "Report effective CLI invocation and observe shutdown signals."
)]
struct Arguments {
    #[arg(long)]
    required: String,
    #[arg(long, env = DERIVED)]
    tag: Vec<String>,
    #[command(flatten)]
    layers: Layers,
    #[arg(long)]
    wait: bool,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() -> ExitCode {
    rasm_cli::run(
        Program { scopes: vec![], .. },
        io::stderr,
        Identity::new(),
        |_: &Arguments| Builder::new_current_thread(),
        async |Invocation {
                   args,
                   folders,
                   settings,
                   export,
                   ..
               },
               mut signals| {
            let variables = |rows: Vec<(std::ffi::OsString, std::ffi::OsString)>| {
                rows.into_iter()
                    .map(|(name, value)| (name.into_string().ok(), value.into_string().ok()))
                    .collect::<Vec<_>>()
            };
            let rendered = json!({
                "required": args.required,
                "tags": args.tag,
                "layers": args.layers.settings.iter().map(|path| path.as_str()).collect::<Vec<_>>(),
                "settings": variables(settings),
                "export": variables(export),
                "log": folders[Folder::Output(Artifact::Log)].as_ref().map(|path| path.as_str()),
                "image": folders[Folder::Output(Artifact::Image)].as_ref().map(|path| path.as_str()),
                "cache": folders[Folder::Cache].as_ref().map(|path| path.as_str()),
                "state": folders[Folder::State].as_ref().map(|path| path.as_str()),
                "runtime": folders[Folder::Runtime].as_ref().map(|path| path.as_str()),
            });
            let mut stdout = tokio::io::stdout();
            stdout
                .write_all(format!("{rendered}\n").as_bytes())
                .await
                .map_err(CommandError::from)?;
            OptionFuture::from(args.wait.then(async || {
                stdout.flush().await.map_err(CommandError::from)?;
                signals.next().await.ok_or_else(|| CommandError::Io {
                    operation: CommandOperation::Signal,
                    source: io::ErrorKind::UnexpectedEof.into(),
                })?;
                stdout
                    .write_all(b"shutdown\n")
                    .await
                    .map_err(CommandError::from)
            }))
            .await
            .transpose()?;
            Ok::<_, NEVec<CommandError>>(())
        },
    )
}
