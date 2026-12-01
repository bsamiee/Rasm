#![feature(default_field_values, deref_patterns, error_reporter, integer_casts, lock_value_accessors, nonpoison_mutex, sync_nonpoison, try_blocks_heterogeneous)]

use core::fmt;
use core::time::Duration;
use std::env::JoinPathsError;
use std::error::Report;
use std::io;
use std::process::ExitCode;
use std::sync::Arc;

use camino::{Utf8Path, Utf8PathBuf};
use clap::Parser;
use futures::StreamExt as _;
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_cli::{CommandError, Invocation};
use rasm_mcp::{McpError, Next, Remedy, Router, Settings, Shared};
use rasm_telemetry::process::Program;
use rmcp::ServiceExt as _;
use rmcp::model::Implementation;
use rmcp::service::ServerInitializeError;
use tokio::runtime::Builder;
use tokio::time;
use tokio_util::task::TaskTracker;
use tracing_subscriber::layer::Identity;

use crate::tools::{Derang, read_call, resume_call, session_call};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display)]
#[display(rename_all = "lowercase")]
enum Argument {
    Language,
    #[display("program, module, test, or url")]
    Launched,
    #[display("pid, address, or websocket")]
    Attached,
    #[display("settings specifier")]
    Specifier,
    Reference,
    #[display("child address")]
    Address,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about = "MCP server over stdio that drives debug adapters for agents")]
struct Arguments {
    #[arg(long, default_value = ".", value_parser = canonical, value_hint = clap::ValueHint::DirPath, help = "Folder whose project environment resolves adapters when the client states no root")]
    folder: Utf8PathBuf,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
enum Reason {
    Failed,
    Missing,
    Unreadable,
    Required,
    #[display("not an object file")]
    NotObject,
    #[display("stale build")]
    Stale,
    #[display("no process")]
    Gone,
    Refused,
    Timeout,
    Unreachable,
    #[display("adapter died")]
    Died,
    #[display("session not started")]
    Unstarted,
    #[display("session ended")]
    Ended,
    Unknown,
    Absent,
    #[display("program running")]
    Running,
    Expired,
    Unmatched,
    Undeclared,
    #[display("no stop")]
    Unpaused,
    #[display("adapter frame")]
    AdapterFrame,
    Cancelled,
}

macro_rules! faults {
    ($($variant:ident($fault:ty)),+ $(,)?) => {
        #[derive(Debug, Clone, thiserror::Error)]
        enum Fault {
            $(#[error(transparent)] $variant(Arc<$fault>)),+
        }
        $(impl From<$fault> for Fault {
            fn from(value: $fault) -> Self { Self::$variant(Arc::new(value)) }
        })+
    };
}

faults! {
    Io(io::Error),
    Decoded(serde_path_to_error::Error<serde_json::Error>),
    Environ(serde_path_to_error::Error<serde::de::value::Error>),
    Encoded(serde_json::Error),
    Manifest(toml::de::Error),
    Processes(sysinfo::Error),
    Signal(nix::Error),
    Sockets(netstat2::error::Error),
    Found(which::Error),
    Object(object::Error),
    Joined(JoinPathsError),
    Elapsed(time::error::Elapsed),
    Mcp(McpError),
    Initialize(ServerInitializeError),
    Session(DerangError),
}

#[derive(Debug, Clone, thiserror::Error)]
enum DerangError {
    #[error("{reason}: {subject}")]
    Refused { reason: Reason, subject: String },
    #[error("{reason}: {subject}")]
    Failed { reason: Reason, subject: String, source: Fault },
}

impl Reason {
    fn of(self, subject: impl fmt::Display) -> DerangError { DerangError::Refused { reason: self, subject: subject.to_string() } }

    fn by(self, subject: impl fmt::Display, source: impl Into<Fault>) -> DerangError { DerangError::Failed { reason: self, subject: subject.to_string(), source: source.into() } }
}

impl Remedy for DerangError {
    fn next(&self) -> Option<Next> {
        let (Self::Refused { reason, subject: _ } | Self::Failed { reason, subject: _, source: _ }) = self;
        match reason {
            Reason::Unknown => Some(Next::Call(session_call([("action", "list".into())]))),
            Reason::Ended => Some(Next::Call(session_call([("action", "restart".into())]))),
            Reason::Absent => Some(Next::Call(read_call([("of", "frames".into())]))),
            Reason::Expired => Some(Next::Call(read_call([("of", "scopes".into())]))),
            Reason::Died => Some(Next::Call(read_call([("of", "output".into())]))),
            Reason::Unpaused => Some(Next::Call(resume_call([("action", "wait".into())]))),
            Reason::Running => Some(Next::Call(resume_call([("action", "pause".into())]))),
            Reason::Required | Reason::Unmatched | Reason::Undeclared | Reason::Timeout | Reason::Cancelled => Some(Next::Retry),
            Reason::Failed
            | Reason::Missing
            | Reason::Unreadable
            | Reason::NotObject
            | Reason::Stale
            | Reason::Gone
            | Reason::Refused
            | Reason::Unreachable
            | Reason::Unstarted
            | Reason::AdapterFrame => None,
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn canonical(given: &str) -> io::Result<Utf8PathBuf> { Utf8Path::new(given).canonicalize_utf8() }

fn listed<T>(items: &[T]) -> impl fmt::Display + '_
where T: fmt::Display {
    fmt::from_fn(move |formatter| if items.is_empty() { formatter.write_str("none") } else { write!(formatter, "{}", items.iter().format(", ")) })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() -> ExitCode {
    rasm_cli::run(
        Program { scopes: vec![(env!("CARGO_CRATE_NAME"), None)], .. },
        io::stderr,
        Identity::new(),
        |_: &Arguments| Builder::new_multi_thread(),
        async |Invocation { args: Arguments { folder }, executable: _, styles: _, folders: _, filter: _, parent: _, settings: _, export: _ }| {
            let mut signals = rasm_cli::signals()?;
            let tracker = TaskTracker::new();
            let settings = Settings {
                instructions: Some(
                    concat!(
                        "Answers of a stopped session carry the stop, its frames, and the locals of the first frame with source, or the locals that changed since the last stop in that frame, ",
                        "and every answer leads with what any session did since the last call.",
                    )
                    .to_owned(),
                ),
                retention: Duration::from_hours(4),
                ..
            };
            let identity = Implementation::new(env!("CARGO_PKG_NAME"), env!("CARGO_PKG_VERSION"));
            let served = async {
                let shared = Shared::new(64, async |notifier| Router::new(identity, settings, notifier, async |routers| Derang::build(&routers, tracker.clone(), folder.clone())).await)
                    .await
                    .map_err(|source| Reason::Failed.by("tool router", source))?;
                let streams = rasm_process::standard(None).map_err(|source| Reason::Failed.by("standard streams", source))?;
                let running = shared.connection().serve(streams).await.map_err(|source| Reason::Failed.by("MCP initialize", source))?;
                Ok::<_, DerangError>((shared, running))
            };
            let (shared, running) = match served.await {
                Ok(held) => held,
                Err(failure) => {
                    tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(failure), "derang did not start serving");
                    return Ok::<_, NEVec<CommandError>>(ExitCode::from(sysexits::ExitCode::Software));
                }
            };
            tokio::select! {
                _ = signals.next() => (),
                waited = running.waiting() => waited.map_or_else(|error| tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(error), "derang service task failed"), drop),
            }
            drop(shared);
            tracker.close();
            tokio::select! {
                _ = signals.next() => tracing::warn!("signal cut the sessions' release short"),
                () = tracker.wait() => (),
                () = time::sleep(Duration::from_secs(20)) => tracing::warn!("sessions outlived their release"),
            }
            Ok(ExitCode::SUCCESS)
        },
    )
}

mod adapter;
mod dap;
mod session;
mod tools;
