#![feature(default_field_values, deref_patterns, error_reporter, integer_casts, lock_value_accessors, nonpoison_mutex, sync_nonpoison)]

use core::net::SocketAddr;
use core::time::Duration;
use core::{fmt, iter};
use std::env::JoinPathsError;
use std::error::Report;
use std::io;
use std::process::{ExitCode, ExitStatus};
use std::sync::Arc;

use camino::{FromPathBufError, Utf8Path, Utf8PathBuf};
use clap::Parser;
use futures::StreamExt as _;
use itertools::Itertools as _;
use nix::sys::signal::Signal;
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_cli::{CommandError, Invocation};
use rasm_mcp::{McpError, Next, Remedy, Router, Settings, Shared};
use rasm_telemetry::process::Program;
use rmcp::ServiceExt as _;
use rmcp::model::Implementation;
use rmcp::service::ServerInitializeError;
use serde::de::value;
use tokio::runtime::Builder;
use tokio::time;
use tokio::time::error::Elapsed;
use tokio_util::task::TaskTracker;
use tracing_subscriber::layer::Identity;

use crate::adapter::{CODE, Language, Step, Unreachable};
use crate::session::{Capability, Stranded};
use crate::tools::{Action, Derang, Lifecycle, Of, Read, Resume, Sessions};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
enum Part {
    #[display("frame {_0}")]
    Frame(usize),
    #[display("thread")]
    Thread,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about = "MCP server over stdio that drives debug adapters for agents")]
struct Arguments {
    #[arg(long, default_value = ".", value_parser = canonical, value_hint = clap::ValueHint::DirPath, help = "Folder whose project environment resolves adapters when the client states no root")]
    folder: Utf8PathBuf,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum DerangError {
    #[error("session {} unknown, sessions {}", fmt::from_fn(|text| match asked {
        Some(key) => write!(text, "{key}"),
        None => text.write_str("target"),
    }), listed(held))]
    Session { asked: Option<u32>, held: Vec<u32> },
    #[error("program exited{}", fmt::from_fn(|text| code.map_or(Ok(()), |code| write!(text, ", code {code}"))))]
    Exited { code: Option<u64> },
    #[error("session failed")]
    Failed { source: Arc<Self> },
    #[error("session detached")]
    Detached,
    #[error("{part} absent")]
    Absent { part: Part },
    #[error("ref {reference} read at an earlier stop")]
    Expired { reference: u64 },
    #[error("adapter connection closed{}", fmt::from_fn(|text| stranded.map_or(Ok(()), |stranded| write!(text, ", program {stranded}"))))]
    Died { stranded: Option<Stranded>, source: Option<Arc<io::Error>> },
    #[error("pause stopped nothing in {} s", waited.as_secs())]
    Unpaused { waited: Duration },
    #[error("program running, evaluate takes a stop")]
    Running,
    #[error(transparent)]
    Retry(#[from] Retry),
    #[error(transparent)]
    Fault(#[from] Fault),
    #[error(transparent)]
    File(#[from] io::Error),
    #[error(transparent)]
    Path(#[from] FromPathBufError),
    #[error(transparent)]
    Joined(#[from] JoinPathsError),
    #[error(transparent)]
    Processes(#[from] sysinfo::Error),
    #[error(transparent)]
    Sockets(#[from] netstat2::error::Error),
}

#[derive(Debug, thiserror::Error)]
enum Retry {
    #[error("ref {reference} read under {frames} frames")]
    Shared { reference: u64, frames: usize },
    #[error("statement {statement} in {file}, lines {}", listed(lines))]
    Statement { statement: String, file: Utf8PathBuf, lines: Vec<u32> },
    #[error("statement given for source name {name}, give line")]
    Named { name: String },
    #[error("source name {name} for {language}")]
    Source { name: String, language: Language },
    #[error("exception filters {}, declared {}", listed(unknown), listed(declared))]
    Filters { unknown: Vec<String>, declared: Vec<String> },
    #[error("scope {name}, scopes {}", listed(held))]
    Scope { name: String, held: Vec<String> },
    #[error("{capability} undeclared by the adapter")]
    Undeclared { capability: Capability },
    #[error("{language} takes no {target}")]
    Unsupported { language: Language, target: &'static str },
    #[error("initialized event absent after {} s", limit.as_secs())]
    Handshake { limit: Duration, source: Elapsed },
    #[error("process {pid} ran no Python in {} s, blocked in a call", limit.as_secs())]
    Injection { pid: u32, limit: Duration, source: Elapsed },
    #[error("inspector at {address} closed after {} s", limit.as_secs())]
    Inspector { address: SocketAddr, limit: Duration, source: Elapsed },
    #[error("call cancelled")]
    Cancelled,
}

#[derive(Debug, thiserror::Error)]
enum Fault {
    #[error("program {index} unknown")]
    Program { index: usize },
    #[error("pause stopped in an adapter frame")]
    AdapterFrame,
    #[error("adapter refused {command}{}", fmt::from_fn(|text| iter::chain(message, detail).try_for_each(|part| write!(text, ", {part}"))))]
    Refused { command: &'static str, message: Option<String>, detail: Option<String> },
    #[error("answer to {command} undecodable")]
    Answer { command: &'static str, source: serde_path_to_error::Error<serde_json::Error> },
    #[error("request {command} unencodable")]
    Request { command: &'static str, source: serde_json::Error },
    #[error("session unstarted: {}\n  adapter output:{}", Report::new(cause), output.iter().format_with("", |line, write| write(&format_args!("\n  {line}"))))]
    Unstarted { cause: Arc<DerangError>, output: Vec<String> },
    #[error("{step} in {folder} unstarted")]
    Tool { step: Step, folder: Utf8PathBuf, source: io::Error },
    #[error("{step} in {folder} ended {status}{}", stderr.lines().format_with("", |line, write| write(&format_args!("\n  {line}"))))]
    Exit { step: Step, folder: Utf8PathBuf, status: ExitStatus, stderr: String },
    #[error("{step} in {folder} printed undecodable output")]
    Decoded { step: Step, folder: Utf8PathBuf, source: serde_path_to_error::Error<serde_json::Error> },
    #[error("{program} absent from the PATH of {folder}")]
    Missing { program: &'static str, folder: Utf8PathBuf, source: which::Error },
    #[error("{name} absent from the PATH of {folder}")]
    Unfound { name: &'static str, folder: Utf8PathBuf },
    #[error("{CODE} absent, whose Code Helper (Plugin) runs the ExtendScript adapter")]
    Helper,
    #[error("CoreCLR debugger pipe of process {pid} absent from {folder}")]
    Pipe { pid: u32, folder: Utf8PathBuf },
    #[error("{changed} changed after {module} was built")]
    Stale { changed: Utf8PathBuf, module: Utf8PathBuf },
    #[error("{program} holds no object file")]
    Object { program: Utf8PathBuf, source: object::Error },
    #[error("process {pid} absent")]
    Gone { pid: u32 },
    #[error("environment of process {pid} unreadable")]
    Environ { pid: u32, source: serde_path_to_error::Error<value::Error> },
    #[error("{signal} to process {pid} refused")]
    Signal { signal: Signal, pid: u32, source: nix::Error },
    #[error("python attach by pid {pid}, {cause}; restart it under {python} -m debugpy --listen 127.0.0.1:5678, attach by address")]
    Debugpy { pid: u32, python: Utf8PathBuf, cause: Unreachable },
    #[error("debugpy in process {pid} refused: {refusal}")]
    Injected { pid: u32, refusal: String },
    #[error("{address} unreachable")]
    Connect { address: SocketAddr, source: io::Error },
    #[error("adapter {program} unstarted")]
    Adapter { program: Utf8PathBuf, source: io::Error },
    #[error("child session names no address")]
    Unaddressed,
    #[error("child address port {port} unresolved")]
    Lookup { port: u16, source: io::Error },
    #[error("adapter configuration unreadable")]
    Configuration { source: serde_path_to_error::Error<serde_json::Error> },
    #[error("{manifest} unreadable")]
    Manifest { manifest: Utf8PathBuf, source: toml::de::Error },
    #[error("exit of process {pid} unwatched")]
    Watch { pid: u32, source: io::Error },
}

#[derive(Debug, thiserror::Error)]
enum Serving {
    #[error(transparent)]
    Signals(#[from] CommandError),
    #[error("tool router refused")]
    Router { source: McpError },
    #[error("standard streams unattached")]
    Streams { source: io::Error },
    #[error("MCP initialize failed")]
    Initialize { source: Box<ServerInitializeError> },
}

impl Remedy for DerangError {
    fn next(&self) -> Option<Next> {
        let called = match self {
            Self::Session { asked: _, held: _ } => tools::followed(Derang::session_tool_attr, &Sessions { lifecycle: Lifecycle::List }),
            Self::Exited { code: _ } | Self::Failed { source: _ } | Self::Detached => tools::followed(Derang::session_tool_attr, &Sessions { lifecycle: Lifecycle::Restart { session: None } }),
            Self::Absent { part: _ } => tools::followed(Derang::read_tool_attr, &Read { session: None, of: Of::Frames { thread: None, start: None }, target: None }),
            Self::Expired { reference: _ } => tools::followed(Derang::read_tool_attr, &Read { session: None, of: Of::Scopes { thread: None, frame: 0, scope: None }, target: None }),
            Self::Died { stranded: _, source: _ } => tools::followed(Derang::read_tool_attr, &Read { session: None, of: Of::Output { since: 0 }, target: None }),
            Self::Unpaused { waited: _ } => tools::followed(Derang::resume_tool_attr, &Resume { action: Action::Wait, session: None, thread: None, target: None, wait_seconds: None }),
            Self::Running => tools::followed(Derang::resume_tool_attr, &Resume { action: Action::Pause, session: None, thread: None, target: None, wait_seconds: None }),
            Self::Retry(_) => return Some(Next::Retry),
            Self::Fault(_) | Self::File(_) | Self::Path(_) | Self::Joined(_) | Self::Processes(_) | Self::Sockets(_) => None,
        };
        called.map(Next::Call)
    }
}

impl From<Serving> for NEVec<Serving> {
    fn from(value: Serving) -> Self { Self::new(value) }
}

impl From<Serving> for sysexits::ExitCode {
    fn from(value: Serving) -> Self {
        match value {
            Serving::Signals(source) => source.into(),
            Serving::Streams { source } => source.into(),
            Serving::Router { source: _ } | Serving::Initialize { source: _ } => Self::Software,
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
            let mut signals = rasm_cli::signals().map_err(Serving::from)?;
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
            let built = Shared::new(64, async |notifier| Router::new(identity, settings, notifier, async |routers| Derang::build(&routers, tracker.clone(), folder.clone())).await);
            let shared = built.await.map_err(|source| Serving::Router { source })?;
            let streams = rasm_process::standard(None).map_err(|source| Serving::Streams { source })?;
            let running = shared.connection().serve(streams).await.map_err(|source| Serving::Initialize { source: Box::new(source) })?;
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
            Ok::<_, NEVec<Serving>>(ExitCode::SUCCESS)
        },
    )
}

mod adapter;
mod breakpoints;
mod dap;
mod report;
mod session;
mod tools;
