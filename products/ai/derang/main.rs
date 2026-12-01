#![feature(default_field_values, deref_patterns, error_reporter, integer_casts, lock_value_accessors, nonpoison_mutex, sync_nonpoison, try_blocks_heterogeneous)]

use core::fmt;
use core::net::SocketAddr;
use core::time::Duration;
use std::env::JoinPathsError;
use std::error::Report;
use std::io;
use std::path::PathBuf;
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

use crate::adapter::{Language, Resolver, Step, Unreachable};
use crate::dap::DapError;
use crate::session::Capability;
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

#[derive(Debug, thiserror::Error)]
enum DerangError {
    #[error("{step} in {folder} did not run")]
    Unstarted { step: Step, folder: Utf8PathBuf, source: io::Error },
    #[error("{step} in {folder} refused{}", fmt::from_fn(|formatter| stderr.lines().try_for_each(|line| write!(formatter, "\n  {line}"))))]
    Refusing { step: Step, folder: Utf8PathBuf, stderr: String },
    #[error("{step} in {folder} answered undecodable text")]
    Undecodable { step: Step, folder: Utf8PathBuf, source: serde_path_to_error::Error<serde_json::Error> },
    #[error("missing: {program} on the PATH {resolver} gives in {folder}")]
    Missing { program: &'static str, resolver: Resolver, folder: Utf8PathBuf, source: Option<which::Error> },
    #[error("PATH: entries unjoinable")]
    Path { source: JoinPathsError },
    #[error("path: {} is no UTF-8", path.display())]
    Unnamed { path: PathBuf },
    #[error("unreadable: {file}")]
    Source { file: Utf8PathBuf, source: io::Error },
    #[error("manifest: {file} undecodable")]
    Manifest { file: Utf8PathBuf, source: toml::de::Error },
    #[error("{argument} required")]
    Required { argument: Argument },
    #[error("not an object file: {program}, launch the program its build writes")]
    NotObject { program: Utf8PathBuf, source: object::Error },
    #[error("stale build: {changed} newer than {program}")]
    Stale { program: Utf8PathBuf, changed: Utf8PathBuf },
    #[error("processes unread")]
    Processes { source: sysinfo::Error },
    #[error("no process: {pid}")]
    NoProcess { pid: u32 },
    #[error("environment of process {pid} undecodable")]
    Environ { pid: u32, source: serde_path_to_error::Error<serde::de::value::Error> },
    #[error("SIGCONT to process {pid} refused")]
    Signal { pid: u32, source: nix::Error },
    #[error("no CoreCLR debugger pipe: pid {pid}, TMPDIR {folder}")]
    Pipe { pid: u32, folder: Utf8PathBuf },
    #[error("refused: python attach by pid {pid}, {cause}; restart it under {python} -m debugpy --listen 127.0.0.1:5678, attach by address")]
    PythonPid { pid: u32, python: Utf8PathBuf, cause: Unreachable },
    #[error("timeout: process {pid} ran no Python in {} s, blocked in a call", waited.as_secs())]
    Unreached { pid: u32, waited: Duration, source: time::error::Elapsed },
    #[error("refused: debugpy in process {pid}: {refusal}")]
    Injected { pid: u32, refusal: String },
    #[error("sockets unread")]
    Sockets { source: netstat2::error::Error },
    #[error("source name: {name} names no file a {language} adapter reads")]
    NamedSource { name: String, language: Language },
    #[error("statement: {name} holds no file to match, give line")]
    Unanchored { name: String },
    #[error("statement: {statement} in {file}, lines {}", listed(lines))]
    Statement { file: Utf8PathBuf, statement: String, lines: Vec<u32> },
    #[error("adapter not started: {adapter}")]
    Spawn { adapter: Utf8PathBuf, source: io::Error },
    #[error("connection refused: {address}")]
    Connect { address: SocketAddr, source: io::Error },
    #[error("child address unresolved: port {port}")]
    Lookup { port: u16, source: io::Error },
    #[error("adapter configuration undecodable")]
    Configuration { source: serde_path_to_error::Error<serde_json::Error> },
    #[error("timeout: initialized after {} s", waited.as_secs())]
    Uninitialized { waited: Duration },
    #[error("adapter died{}", match (attached, stopped) {
        (true, true) => ", the target left suspended at its stop",
        (true, false) => ", the target may be suspended",
        (false, true | false) => "",
    })]
    Died { attached: bool, stopped: bool, source: DapError },
    #[error("session not started{}", fmt::from_fn(|formatter| lines.iter().try_for_each(|line| write!(formatter, "\noutput: {line}"))))]
    Opening { source: Arc<Self>, lines: Vec<String> },
    #[error("session failed")]
    Failed { source: Arc<Self> },
    #[error("program exited{}", fmt::from_fn(|formatter| code.map_or(Ok(()), |code| write!(formatter, ": code {code}"))))]
    Ended { code: Option<u64> },
    #[error("session: detached")]
    Released,
    #[error("session: {} unknown, sessions {}", fmt::from_fn(|formatter| match session {
        Some(session) => write!(formatter, "{session}"),
        None => formatter.write_str("target"),
    }), listed(known))]
    Absent { session: Option<u32>, known: Vec<u32> },
    #[error("target: no program {target}")]
    NoTarget { target: usize },
    #[error("frame: none at {index}")]
    NoFrame { index: usize },
    #[error("thread: none")]
    NoThread,
    #[error("pause: adapter repl frame")]
    NoProgramFrame,
    #[error("pause: no stop in {} s", settle.as_secs())]
    PauseIgnored { settle: Duration },
    #[error("evaluate: program running")]
    Running,
    #[error("refused: {capability} undeclared")]
    Undeclared { capability: Capability },
    #[error("filters: {} unknown, declared {}", listed(unknown), listed(declared))]
    Filters { unknown: Vec<String>, declared: Vec<String> },
    #[error("ref: {reference} unread at this stop")]
    Expired { reference: u64 },
    #[error("ref: {reference} read under {frames} frames")]
    Ambiguous { reference: u64, frames: usize },
    #[error("scope: {name} unknown, scopes {}", listed(known))]
    Scope { name: String, known: Vec<String> },
    #[error("call cancelled")]
    Cancelled,
    #[error(transparent)]
    Dap(#[from] DapError),
}

#[derive(Debug, thiserror::Error)]
enum Startup {
    #[error(transparent)]
    Router(#[from] McpError),
    #[error("standard streams unopened")]
    Streams { source: io::Error },
    #[error(transparent)]
    Serve(#[from] Box<ServerInitializeError>),
}

impl Remedy for DerangError {
    fn next(&self) -> Option<Next> {
        match self {
            Self::Absent { session: _, known: _ } | Self::NoTarget { target: _ } => Some(Next::Call(session_call([("action", "list".into())]))),
            Self::Ended { code: _ } | Self::Failed { source: _ } | Self::Released => Some(Next::Call(session_call([("action", "restart".into())]))),
            Self::NoFrame { index: _ } | Self::NoThread => Some(Next::Call(read_call([("of", "frames".into())]))),
            Self::Expired { reference: _ } => Some(Next::Call(read_call([("of", "scopes".into())]))),
            Self::PauseIgnored { settle: _ } => Some(Next::Call(resume_call([("action", "wait".into())]))),
            Self::Running => Some(Next::Call(resume_call([("action", "pause".into())]))),
            Self::PythonPid { pid: _, python: _, cause: _ } => Some(Next::Call(session_call([("action", "attach".into()), ("language", "python".into()), ("address", "127.0.0.1:5678".into())]))),
            Self::Required { argument: _ }
            | Self::Statement { file: _, statement: _, lines: _ }
            | Self::Filters { unknown: _, declared: _ }
            | Self::Ambiguous { reference: _, frames: _ }
            | Self::Scope { name: _, known: _ }
            | Self::Unanchored { name: _ }
            | Self::Undeclared { capability: _ }
            | Self::Uninitialized { waited: _ }
            | Self::Unreached { pid: _, waited: _, source: _ }
            | Self::Cancelled => Some(Next::Retry),
            Self::Unstarted { step: _, folder: _, source: _ }
            | Self::Refusing { step: _, folder: _, stderr: _ }
            | Self::Undecodable { step: _, folder: _, source: _ }
            | Self::Missing { program: _, resolver: _, folder: _, source: _ }
            | Self::Path { source: _ }
            | Self::Unnamed { path: _ }
            | Self::Source { file: _, source: _ }
            | Self::Manifest { file: _, source: _ }
            | Self::NotObject { program: _, source: _ }
            | Self::Stale { program: _, changed: _ }
            | Self::Processes { source: _ }
            | Self::NoProcess { pid: _ }
            | Self::Environ { pid: _, source: _ }
            | Self::Signal { pid: _, source: _ }
            | Self::Pipe { pid: _, folder: _ }
            | Self::Injected { pid: _, refusal: _ }
            | Self::Sockets { source: _ }
            | Self::NamedSource { name: _, language: _ }
            | Self::Spawn { adapter: _, source: _ }
            | Self::Connect { address: _, source: _ }
            | Self::Lookup { port: _, source: _ }
            | Self::Configuration { source: _ }
            | Self::Died { attached: _, stopped: _, source: _ }
            | Self::Opening { source: _, lines: _ }
            | Self::NoProgramFrame
            | Self::Dap(_) => None,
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
                        "derang drives debug adapters for JavaScript and TypeScript, Python, .NET, C and C++, Rust, and Swift. ",
                        "session launches or attaches and makes the new session the target of every later call; answers of a stopped session carry the stop, its frames, and the top frame's locals, ",
                        "or the locals that changed since the last stop in that frame, and answers lead with what any session did since the last call.",
                    )
                    .to_owned(),
                ),
                retention: Duration::from_hours(4),
                ..
            };
            let identity = Implementation::new(env!("CARGO_PKG_NAME"), env!("CARGO_PKG_VERSION"));
            let served = async {
                let shared = Shared::new(64, async |notifier| Router::new(identity, settings, notifier, async |routers| Derang::build(&routers, tracker.clone(), folder.clone())).await).await?;
                let streams = rasm_process::standard(None).map_err(|source| Startup::Streams { source })?;
                let running = shared.connection().serve(streams).await.map_err(Box::new)?;
                Ok::<_, Startup>((shared, running))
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
