#![feature(default_field_values, deref_patterns, error_reporter, integer_casts, lock_value_accessors, nonpoison_mutex, sync_nonpoison, try_blocks_heterogeneous, type_changing_struct_update)]

use core::fmt;
use core::net::SocketAddr;
use core::time::Duration;
use std::error::Report;
use std::io;
use std::process::{ExitCode, ExitStatus};
use std::sync::Arc;

use camino::{Utf8Path, Utf8PathBuf};
use clap::Parser;
use dap_types::Capabilities;
use futures::{FutureExt as _, StreamExt as _};
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use rasm_cli::CommandError;
use rasm_mcp::{Call, HandleError, Hub, Next, Remedy, RouterError, Settings, StdioError};
use rasm_telemetry::process::Program;
use serde::de::value;
use serde_json::json;
use tokio::runtime::Builder;
use tokio::time::error::Elapsed;
use tracing_subscriber::layer::Identity;

use crate::adapter::{CODE, Diagnostics, Invocation, Language, NodeActivation, Unreachable};
use crate::session::{Left, Stranded};
use crate::tools::{Action, Derang, Lifecycle, Opened, Read, Resume, SessionId, Subject};
use crate::uxp::UxpError;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about)]
struct Arguments {
    #[arg(long, default_value = ".", value_parser = |given: &str| Utf8Path::new(given).canonicalize_utf8(), value_hint = clap::ValueHint::DirPath)]
    #[arg(help = "Folder whose project environment resolves adapters")]
    folder: Utf8PathBuf,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum DerangError {
    #[error("session {session}")]
    Session { session: SessionId, program: Option<usize>, source: Box<Self> },
    #[error("held by session {holder}")]
    Held { holder: SessionId, source: Box<Self> },
    #[error("session")]
    Handle(#[from] HandleError<SessionId>),
    #[error("program exited{}", fmt::from_fn(|text| code.map_or(Ok(()), |code| write!(text, ", code {code}"))))]
    Exited { code: Option<u64> },
    #[error("session failed")]
    Failed { source: Arc<Self> },
    #[error("session detached")]
    Detached,
    #[error("thread absent")]
    Thread,
    #[error("frame {frame} absent")]
    Frame { frame: usize },
    #[error("no exception at this stop")]
    Unthrown,
    #[error("adapter connection closed{}", fmt::from_fn(|text| stranded.map_or(Ok(()), |stranded| write!(text, ", program {stranded}"))))]
    Died { stranded: Option<Stranded>, source: Option<Arc<io::Error>> },
    #[error("pause stopped nothing in {} s", waited.as_secs())]
    Unpaused { waited: Duration },
    #[error(transparent)]
    Fault(#[from] Fault),
    #[error(transparent)]
    File(#[from] io::Error),
}

#[derive(Debug, thiserror::Error)]
enum Fault {
    #[error("statement {statement} in {file}, lines [{}]", lines.iter().format(", "))]
    Statement { statement: String, file: Utf8PathBuf, lines: Vec<u32> },
    #[error("statement given for source name {name}, give line")]
    Named { name: String },
    #[error("source name {name} for {language}")]
    SourceName { name: String, language: Language },
    #[error("{given} absent from [{}]", held.iter().format(", "))]
    Absent { given: String, held: Vec<String> },
    #[error("{} undeclared by the adapter", json!(wanted))]
    Undeclared { wanted: Box<Capabilities> },
    #[error("{watch} unwatchable: {reason}")]
    Unwatchable { watch: String, reason: String },
    #[error("{watch} refers to no stop of this session")]
    Unwatched { watch: String },
    #[error("filter {filter} takes no condition")]
    Unconditioned { filter: String, source: value::Error },
    #[error("{language} takes no {target}")]
    Unsupported { language: Language, target: &'static str },
    #[error("{target} implies no language, give language")]
    Language { target: Box<Opened> },
    #[error("adapter session unconfigured after {} s", limit.as_secs())]
    Handshake { limit: Duration, source: Elapsed },
    #[error("Node inspector of process {pid} did not answer in {} s", limit.as_secs())]
    Inspector { pid: u32, limit: Duration, source: Elapsed },
    #[error("call cancelled")]
    Cancelled,
    #[error("program {index} unknown")]
    Program { index: usize },
    #[error("adapter refused {}", [Some(*command), message.as_deref(), detail.as_deref()].into_iter().flatten().dedup().format(", "))]
    Refused { command: &'static str, message: Option<String>, detail: Option<String> },
    #[error("answer to {command} undecodable")]
    Answer { command: &'static str, source: serde_path_to_error::Error<serde_json::Error> },
    #[error("frame source {path} unparsable")]
    Source { path: String, source: url::ParseError },
    #[error(
        "session unstarted: {}, program {left}{}",
        Report::new(cause),
        output.iter().dedup_with_count().format_with("", |(times, line), write| match times {
            1 => write(&format_args!("\n  {line}")),
            counted => write(&format_args!("\n  {line}, {counted} times")),
        })
    )]
    Unstarted { cause: Arc<DerangError>, output: Vec<String>, left: Left },
    #[error("{invocation} in {folder} unstarted")]
    Tool { invocation: Box<Invocation>, folder: Utf8PathBuf, source: io::Error },
    #[error("{invocation} in {folder} ended {status}{}", stderr.lines().format_with("", |line, write| write(&format_args!("\n  {line}"))))]
    Exit { invocation: Box<Invocation>, folder: Utf8PathBuf, status: ExitStatus, stderr: String },
    #[error("{invocation} in {folder} printed undecodable output")]
    Decoded { invocation: Box<Invocation>, folder: Utf8PathBuf, source: serde_path_to_error::Error<serde_json::Error> },
    #[error("dotnet absent from the PATH of {folder}, which {program} runs under; launch its apphost {}, or give cwd a folder whose environment holds dotnet", program.with_extension(""))]
    Host { program: Utf8PathBuf, folder: Utf8PathBuf },
    #[error("{name} absent from the PATH of {folder}")]
    Missing { name: &'static str, folder: Utf8PathBuf, source: which::Error },
    #[error("{CODE} absent, whose Code Helper (Plugin) runs the ExtendScript adapter")]
    Helper,
    #[error("CoreCLR debugger pipe of process {pid} absent from {folder}: {}", fmt::from_fn(|text| match disabled {
        Some(variable) => write!(text, "{variable}=0 disables it; restart the process without {variable}"),
        None => write!(text, "process {pid} runs no CoreCLR runtime"),
    }))]
    Pipe { pid: u32, folder: Utf8PathBuf, disabled: Option<Diagnostics> },
    #[error("{program} holds no object file")]
    Object { program: Utf8PathBuf, source: object::Error },
    #[cfg(target_os = "macos")]
    #[error("{program} {signing}; debug an own build, or a copy signed ad hoc with codesign --force --sign - <copy>")]
    Signed { program: Utf8PathBuf, signing: adapter::Signing },
    #[error("process {pid} absent")]
    Gone { pid: u32 },
    #[error("environment of process {pid} unreadable")]
    Environ { pid: u32, source: serde_path_to_error::Error<value::Error> },
    #[cfg(unix)]
    #[error("{signal} to process {pid} refused")]
    Signal { signal: nix::sys::signal::Signal, pid: u32, source: nix::Error },
    #[error("python attach by pid {pid}: {cause}")]
    Debugpy { pid: u32, cause: Unreachable },
    #[error("debugpy in process {pid} refused: {refusal}")]
    Injected { pid: u32, refusal: String },
    #[error("{address} unreachable")]
    Connect { address: SocketAddr, source: io::Error },
    #[error("Node inspector of process {pid}: {cause}")]
    NodeActivation { pid: u32, cause: NodeActivation },
    #[error("child session names no address")]
    Unaddressed,
    #[error("adapter configuration unreadable")]
    Configuration { source: serde_path_to_error::Error<serde_json::Error> },
    #[error(transparent)]
    Uxp(#[from] UxpError),
}

#[derive(Debug, thiserror::Error)]
enum Serving {
    #[error(transparent)]
    Signals(#[from] CommandError),
    #[error("tool router refused")]
    Router(#[from] RouterError),
    #[error(transparent)]
    Stdio(#[from] StdioError),
}

impl Remedy for DerangError {
    fn next(&self) -> Option<Next> {
        let (session, program, failed) = match self {
            Self::Session { session, program, source } => (Some(*session), *program, &**source),
            Self::Held { .. }
            | Self::Handle(_)
            | Self::Exited { .. }
            | Self::Failed { .. }
            | Self::Detached
            | Self::Thread
            | Self::Frame { .. }
            | Self::Unthrown
            | Self::Died { .. }
            | Self::Unpaused { .. }
            | Self::Fault(_)
            | Self::File(_) => (None, None, self),
        };
        let lifecycle = |asked: Lifecycle| Call::new(Derang::session_tool_attr, &asked);
        let read = |of: Subject| session.map(|session| Call::new(Derang::read_tool_attr, &Read { session, of, program }));
        let call = match failed {
            Self::Held { holder, .. } => Some(lifecycle(Lifecycle::Detach { session: *holder, terminate: false })),
            Self::Handle(_) => Some(lifecycle(Lifecycle::List)),
            Self::Exited { .. } | Self::Failed { .. } | Self::Detached => session.map(|session| lifecycle(Lifecycle::Restart { session })),
            Self::Thread | Self::Frame { .. } | Self::Unthrown => read(Subject::Frames { .. }),
            Self::Died { .. } => read(Subject::Output { since: 0 }),
            Self::Unpaused { .. } => session.map(|session| Call::new(Derang::resume_tool_attr, &Resume { action: Action::Wait, session, program, .. })),
            Self::Session { .. } | Self::Fault(_) | Self::File(_) => None,
        };
        call.map(Next::Call)
    }
}

impl From<Serving> for sysexits::ExitCode {
    fn from(value: Serving) -> Self {
        match value {
            Serving::Signals(source) => source.into(),
            Serving::Stdio(source) => source.into(),
            Serving::Router(_) => Self::Software,
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() -> ExitCode {
    rasm_cli::run(
        Program { scopes: vec![(env!("CARGO_CRATE_NAME"), None)], .. },
        io::stderr,
        Identity::new(),
        |_: &Arguments| Builder::new_multi_thread(),
        async |rasm_cli::Invocation { args: Arguments { folder }, .. }| {
            let instructions = "program indexes a session's programs, 0 the root and higher its children, and defaults to the one that stopped, as thread defaults to its stopped thread";
            let settings = Settings { instructions: Some(instructions.to_owned()), always_load: true, .. };
            let served = try bikeshed Result<(), Serving> {
                let mut signals = rasm_cli::signals()?;
                let hub = Hub::routed(rasm_mcp::implementation!(), settings, async |routers| Derang::build(&routers, folder.clone())).await?;
                hub.stdio(signals.next().map(drop)).await?;
            };
            served.map_err(NEVec::new)
        },
    )
}

mod adapter;
mod dap;
mod session;
mod tools;
mod uxp;
