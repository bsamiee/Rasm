use core::fmt;
use core::net::SocketAddr;
use core::time::Duration;
use std::error::Report;
use std::io;
use std::process::ExitStatus;
use std::sync::Arc;

use camino::Utf8PathBuf;
use dap_types::Capabilities;
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use rasm_mcp::errors::{Next, Remedy};
use rasm_mcp::handles::HandleError;
use rasm_mcp::report::Call;
use serde::de::value;
use serde_json::json;
use tokio::time::error::Elapsed;

use crate::adapter::attach::{DebugpyFailure, InspectorFailure};
use crate::adapter::configuration::CODE;
use crate::adapter::target::Target;
use crate::adapter::{Invocation, Language};
use crate::session::inspection::{Read, Subject};
use crate::session::shutdown::{DetachOutcome, Ending};
use crate::session::stops::{Action, Resume};
use crate::session::{SessionId, Suspension};
use crate::tools::{Derang, Lifecycle};
use crate::uxp::UxpError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum DerangError {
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
    #[error("program {program} changed while reading its stop")]
    StaleStop { program: usize },
    #[error("ref {reference} is absent from the current stop of program {program}")]
    Reference { program: usize, reference: u64 },
    #[error("no exception at this stop")]
    Unthrown,

    #[error("adapter connection closed{}", fmt::from_fn(|text| suspension.map_or(Ok(()), |suspension| write!(text, ", program {suspension}"))))]
    Died { suspension: Option<Suspension>, source: Option<Arc<io::Error>> },
    #[error("pause stopped nothing in {} s", waited.as_secs())]
    Unpaused { waited: Duration },

    #[error(transparent)]
    Fault(#[from] Fault),
    #[error(transparent)]
    File(#[from] io::Error),
}

impl Remedy for DerangError {
    fn next(&self) -> Option<Next> {
        fn remedy(failure: &DerangError, session: Option<SessionId>, program: Option<usize>) -> Option<Call> {
            let lifecycle = |asked: Lifecycle| Call::new(Derang::session_tool_attr, &asked);
            let read = |of: Subject| session.map(|session| Call::new(Derang::read_tool_attr, &Read { session, of, program }));
            match failure {
                DerangError::Session { session: id, program: index, source } => remedy(source, Some(*id), *index),
                DerangError::Held { holder, .. } => Some(lifecycle(Lifecycle::Detach { session: *holder, ending: Ending::Detach })),
                DerangError::Handle(_) => Some(lifecycle(Lifecycle::List)),
                DerangError::Exited { .. } | DerangError::Failed { .. } | DerangError::Detached => session.map(|session| lifecycle(Lifecycle::Restart { session })),
                DerangError::Thread | DerangError::Frame { .. } | DerangError::Unthrown => read(Subject::Frames { thread: None, start: None, count: None }),
                DerangError::Reference { program: index, .. } | DerangError::StaleStop { program: index } =>
                    session.map(|session| Call::new(Derang::read_tool_attr, &Read { session, of: Subject::Frames { thread: None, start: None, count: None }, program: Some(*index) })),
                DerangError::Died { .. } => read(Subject::Output { since: 0 }),
                DerangError::Unpaused { .. } => session.map(|session| Call::new(Derang::resume_tool_attr, &Resume { action: Action::Wait, session, program, .. })),
                DerangError::Fault(_) | DerangError::File(_) => None,
            }
        }
        remedy(self, None, None).map(Next::Call)
    }
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum Fault {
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
    #[error("breakpoint updates failed: {}", errors.iter().map(Report::new).format(", "))]
    BreakpointUpdates { errors: NEVec<DerangError> },
    #[error("{watch} unwatchable: {reason}")]
    Unwatchable { watch: String, reason: String },
    #[error("{watch} refers to no stop of this session")]
    Unwatched { watch: String },
    #[error("filter {filter} takes no condition")]
    Unconditioned { filter: String, source: value::Error },

    #[error("{language} takes no {target}")]
    Unsupported { language: Language, target: &'static str },
    #[error("{target} implies no language, give language")]
    Language { target: Box<Target> },

    #[error("adapter session unconfigured after {} s", limit.as_secs())]
    Handshake { limit: Duration, source: Elapsed },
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
        "session unstarted: {}, program {outcome}{}",
        Report::new(cause),
        output.iter().dedup_with_count().format_with("", |(times, line), write| match times {
            1 => write(&format_args!("\n  {line}")),
            counted => write(&format_args!("\n  {line}, {counted} times")),
        })
    )]
    Unstarted { cause: Arc<DerangError>, output: Vec<String>, outcome: DetachOutcome },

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
    #[error("{name} absent from the environment of {folder}")]
    Environment { name: &'static str, folder: Utf8PathBuf },
    #[error("{} absent, whose Helper (Plugin) runs the ExtendScript adapter", CODE.iter().format(" and "))]
    Helper,
    #[error("CoreCLR debugger pipe of process {pid} absent from {folder}: {}", fmt::from_fn(|text| match disabled {
        Some(variable) => write!(text, "{variable}=0 disables it; restart the process without {variable}"),
        None => write!(text, "process {pid} runs no CoreCLR runtime"),
    }))]
    Pipe { pid: u32, folder: Utf8PathBuf, disabled: Option<&'static str> },
    #[error("{program} unreadable as an object file")]
    Object { program: Utf8PathBuf, source: object::Error },
    #[cfg(target_os = "macos")]
    #[error("{program} {signing}; debug an own build, or a copy signed ad hoc with codesign --force --sign - <copy>")]
    Signed { program: Utf8PathBuf, signing: crate::adapter::configuration::Signing },

    #[error("process {pid} absent")]
    Gone { pid: u32 },
    #[cfg(unix)]
    #[error("{signal} to process {pid} refused")]
    Signal { signal: nix::sys::signal::Signal, pid: u32, source: nix::Error },
    #[error("python attach by pid {pid}: {cause}")]
    Debugpy { pid: u32, cause: DebugpyFailure },
    #[error("debugpy in process {pid} refused: {refusal}")]
    Injection { pid: u32, refusal: String },
    #[error("{address} unreachable")]
    Connect { address: SocketAddr, source: io::Error },
    #[error("Node inspector of process {pid}: {cause}")]
    Inspector { pid: u32, cause: InspectorFailure },

    #[error("child session names no address")]
    Unaddressed,
    #[error("adapter configuration unreadable")]
    Configuration { source: serde_path_to_error::Error<serde_json::Error> },
    #[error(transparent)]
    Uxp(#[from] UxpError),
}
