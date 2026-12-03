#![feature(default_field_values, deref_patterns, error_reporter, integer_casts, lock_value_accessors, nonpoison_mutex, sync_nonpoison, type_changing_struct_update)]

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
use futures::{FutureExt as _, StreamExt as _};
use itertools::Itertools as _;
#[cfg(unix)]
use nix::sys::signal::Signal;
use nonempty_collections::NEVec;
use rasm_cli::CommandError;
use rasm_mcp::{Call, HandleError, Hub, McpError, Next, Remedy, Settings, StdioError};
use rasm_telemetry::process::Program;
use serde::de::value;
use tokio::runtime::Builder;
use tokio::time::error::Elapsed;
use tracing_subscriber::layer::Identity;

#[cfg(target_os = "macos")]
use crate::adapter::Signing;
use crate::adapter::{CODE, Diagnostics, Invocation, Language, NodeActivation, Unreachable};
use crate::session::{Capability, Left, Stranded};
use crate::tools::{Action, Catch, Derang, Edit, Evaluate, Lifecycle, Line, Point, RETENTION, Read, Resume, SessionId, Spec, Start, Subject};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about = "MCP server over stdio that drives debug adapters for agents")]
struct Arguments {
    #[arg(long, default_value = ".", value_parser = canonical, value_hint = clap::ValueHint::DirPath, help = "Folder whose project environment resolves adapters when the client states no root")]
    folder: Utf8PathBuf,
}

#[derive(Debug, Clone)]
enum Called {
    Session(Lifecycle),
    Breakpoints(Edit),
    Resume(Resume),
    Read(Read),
    Evaluate(Evaluate),
}

impl Called {
    const fn program(&self) -> Option<usize> {
        match self {
            Self::Resume(Resume { action: _, session: _, thread: _, program, wait_seconds: _ })
            | Self::Read(Read { session: _, of: _, program })
            | Self::Evaluate(Evaluate { session: _, expression: _, frame: _, thread: _, program, form: _ }) => *program,
            Self::Session(_) | Self::Breakpoints(_) => None,
        }
    }

    fn rearmed(&self, breakpoints: impl FnOnce(&[Spec]) -> Vec<Spec>, filters: impl FnOnce(&[Catch]) -> Vec<Catch>) -> Option<Self> {
        match self {
            Self::Breakpoints(edit) => Some(Self::Breakpoints(Edit { add: breakpoints(&edit.add), exceptions: edit.exceptions.as_deref().map(filters), ..edit.clone() })),
            Self::Session(Lifecycle::Launch(start)) =>
                Some(Self::Session(Lifecycle::Launch(Start { breakpoints: breakpoints(&start.breakpoints), exceptions: start.exceptions.as_deref().map(filters), ..start.clone() }))),
            Self::Session(Lifecycle::Attach(start)) =>
                Some(Self::Session(Lifecycle::Attach(Start { breakpoints: breakpoints(&start.breakpoints), exceptions: start.exceptions.as_deref().map(filters), ..start.clone() }))),
            Self::Session(Lifecycle::List | Lifecycle::Restart { session: _, wait_seconds: _ } | Lifecycle::Detach { session: _, terminate: _ })
            | Self::Resume(_)
            | Self::Read(_)
            | Self::Evaluate(_) => None,
        }
    }
}

impl From<Called> for Call {
    fn from(value: Called) -> Self {
        match value {
            Called::Session(lifecycle) => Self::new(Derang::session_tool_attr, &lifecycle),
            Called::Breakpoints(edit) => Self::new(Derang::breakpoints_tool_attr, &edit),
            Called::Resume(resume) => Self::new(Derang::resume_tool_attr, &resume),
            Called::Read(read) => Self::new(Derang::read_tool_attr, &read),
            Called::Evaluate(evaluate) => Self::new(Derang::evaluate_tool_attr, &evaluate),
        }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum DerangError {
    #[error("session {session}")]
    Session { session: SessionId, called: Box<Called>, source: Box<Self> },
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
    #[error("ref {reference} read at an earlier stop")]
    Expired { reference: u64 },
    #[error("adapter connection closed{}", fmt::from_fn(|text| stranded.map_or(Ok(()), |stranded| write!(text, ", program {stranded}"))))]
    Died { stranded: Option<Stranded>, source: Option<Arc<io::Error>> },
    #[error("pause stopped nothing in {} s", waited.as_secs())]
    Unpaused { waited: Duration },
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
    #[error("target {wanted}, targets {}", listed(held))]
    Target { wanted: String, held: Vec<String> },
    #[error("breakpoint {breakpoint} unset, breakpoints {}", listed(held))]
    Unmatched { breakpoint: String, held: Vec<String> },
    #[error("{capability} undeclared by the adapter")]
    Undeclared { capability: Capability },
    #[error("{language} takes no {target}")]
    Unsupported { language: Language, target: &'static str },
    #[error("{target} implies no language, give language")]
    Language { target: &'static str },
    #[error("adapter session unconfigured after {} s", limit.as_secs())]
    Handshake { limit: Duration, source: Elapsed },
    #[error("Node inspector of process {pid} did not answer in {} s", limit.as_secs())]
    Inspector { pid: u32, limit: Duration, source: Elapsed },
    #[error("call cancelled")]
    Cancelled,
}

#[derive(Debug, thiserror::Error)]
enum Fault {
    #[error("program {index} unknown")]
    Program { index: usize },
    #[error("adapter refused {command}{}", fmt::from_fn(|text| iter::chain(message, detail).dedup().try_for_each(|part| write!(text, ", {part}"))))]
    Refused { command: &'static str, message: Option<String>, detail: Option<String> },
    #[error("answer to {command} undecodable")]
    Answer { command: &'static str, source: serde_path_to_error::Error<serde_json::Error> },
    #[error("request {command} unencodable")]
    Request { command: &'static str, source: serde_json::Error },
    #[error("frame source {path} unparsable")]
    Source { path: String, source: url::ParseError },
    #[error(
        "session unstarted: {}, program {left}{}",
        Report::new(cause),
        fmt::from_fn(|text| {
            let runs = output.iter().dedup_with_count().format_with("", |(times, line), write| match times {
                1 => write(&format_args!("\n  {line}")),
                counted => write(&format_args!("\n  {line}, {counted} times")),
            });
            if output.is_empty() { Ok(()) } else { write!(text, "\n  adapter output:{runs}") }
        })
    )]
    Unstarted { cause: Arc<DerangError>, output: Vec<String>, left: Left },
    #[error("{invocation} in {folder} unstarted")]
    Tool { invocation: Invocation, folder: Utf8PathBuf, source: io::Error },
    #[error("{invocation} in {folder} ended {status}{}", stderr.lines().format_with("", |line, write| write(&format_args!("\n  {line}"))))]
    Exit { invocation: Invocation, folder: Utf8PathBuf, status: ExitStatus, stderr: String },
    #[error("{invocation} in {folder} printed undecodable output")]
    Decoded { invocation: Invocation, folder: Utf8PathBuf, source: serde_path_to_error::Error<serde_json::Error> },
    #[error("dotnet absent from the PATH of {folder}, which {program} runs under; launch its apphost {}, or give cwd a folder whose environment holds dotnet", program.with_extension(""))]
    Host { program: Utf8PathBuf, folder: Utf8PathBuf },
    #[error("{name} absent from the PATH of {folder}")]
    Missing { name: &'static str, folder: Utf8PathBuf, source: Option<which::Error> },
    #[error("{CODE} absent, whose Code Helper (Plugin) runs the ExtendScript adapter")]
    Helper,
    #[error("CoreCLR debugger pipe of process {pid} absent from {folder}: {}", fmt::from_fn(|text| match disabled {
        Some(variable) => write!(text, "{variable}=0 disables it; restart the process without {variable}"),
        None => write!(text, "process {pid} runs no CoreCLR runtime"),
    }))]
    Pipe { pid: u32, folder: Utf8PathBuf, disabled: Option<Diagnostics> },
    #[error("{changed} changed after {module} was built")]
    Stale { changed: Utf8PathBuf, module: Utf8PathBuf },
    #[error("debug info of {module} unreadable")]
    Dwarf { module: Utf8PathBuf, source: gimli::Error },
    #[error("{program} holds no object file")]
    Object { program: Utf8PathBuf, source: object::Error },
    #[cfg(target_os = "macos")]
    #[error("{program} {signing}; debug an own build, or a copy signed ad hoc with codesign --force --sign - <copy>")]
    Signed { program: Utf8PathBuf, signing: Signing },
    #[cfg(target_os = "macos")]
    #[error("code signature of {program} unreadable: {reason}")]
    Signature { program: Utf8PathBuf, reason: String },
    #[error("process {pid} absent")]
    Gone { pid: u32 },
    #[error("environment of process {pid} unreadable")]
    Environ { pid: u32, source: serde_path_to_error::Error<value::Error> },
    #[cfg(unix)]
    #[error("{signal} to process {pid} refused")]
    Signal { signal: Signal, pid: u32, source: nix::Error },
    #[error("python attach by pid {pid}: {cause}")]
    Debugpy { pid: u32, cause: Unreachable },
    #[error("debugpy in process {pid} refused: {refusal}")]
    Injected { pid: u32, refusal: String },
    #[error("{address} unreachable")]
    Connect { address: SocketAddr, source: io::Error },
    #[error("Node inspector of process {pid}: {cause}")]
    NodeActivation { pid: u32, cause: NodeActivation },
    #[error("adapter {program} unstarted")]
    Adapter { program: Utf8PathBuf, source: io::Error },
    #[error("child session names no address")]
    Unaddressed,
    #[error("child address port {port} unresolved")]
    Lookup { port: u16, source: io::Error },
    #[error("adapter configuration unreadable")]
    Configuration { source: serde_path_to_error::Error<serde_json::Error> },
    #[error("exit of process {pid} unwatched")]
    Watch { pid: u32, source: io::Error },
}

#[derive(Debug, thiserror::Error)]
enum Serving {
    #[error(transparent)]
    Signals(#[from] CommandError),
    #[error("tool router refused")]
    Router { source: McpError },
    #[error(transparent)]
    Stdio(#[from] StdioError),
}

impl Remedy for DerangError {
    fn next(&self) -> Option<Next> { self.remedy(None) }
}

impl DerangError {
    fn remedy(&self, failed: Option<(SessionId, &Called)>) -> Option<Next> {
        let called = match (self, failed) {
            (Self::Session { session, called, source }, _) => return source.remedy(Some((*session, &**called))),
            (Self::Retry(retry), _) => return retry.remedy(failed.map(|(_, called)| called)),
            (Self::Held { holder, source: _ }, _) => Called::Session(Lifecycle::Detach { session: *holder, terminate: false }),
            (Self::Handle(_), _) => Called::Session(Lifecycle::List),
            (Self::Exited { code: _ } | Self::Failed { source: _ } | Self::Detached, Some((session, _))) => Called::Session(Lifecycle::Restart { session, .. }),
            (Self::Thread | Self::Frame { frame: _ } | Self::Unthrown, Some((session, called))) => Called::Read(Read { session, of: Subject::Frames { .. }, program: called.program() }),
            (Self::Expired { reference: _ }, Some((session, called))) => Called::Read(Read { session, of: Subject::Scopes { .. }, program: called.program() }),
            (Self::Died { stranded: _, source: _ }, Some((session, called))) => Called::Read(Read { session, of: Subject::Output { since: 0 }, program: called.program() }),
            (Self::Unpaused { waited: _ }, Some((session, called))) => Called::Resume(Resume { action: Action::Wait, session, program: called.program(), .. }),
            (
                Self::Exited { code: _ }
                | Self::Failed { source: _ }
                | Self::Detached
                | Self::Thread
                | Self::Frame { frame: _ }
                | Self::Unthrown
                | Self::Expired { reference: _ }
                | Self::Died { stranded: _, source: _ }
                | Self::Unpaused { waited: _ },
                None,
            )
            | (Self::Fault(_) | Self::File(_) | Self::Path(_) | Self::Joined(_) | Self::Processes(_) | Self::Sockets(_), _) => return None,
        };
        Some(Next::Call(called.into()))
    }
}

impl Retry {
    fn remedy(&self, called: Option<&Called>) -> Option<Next> {
        let retried = match self {
            Self::Statement { statement, file, lines: [line, _, ..] } => called?.rearmed(
                |specs| {
                    specs
                        .iter()
                        .map(|spec| match spec {
                            Spec { point: Point::Source { file: given, line: Line::Statement { statement: stated, near: None }, log }, condition: _, hit: _ }
                                if stated.trim() == statement && Utf8Path::new(given) == file =>
                                Spec { point: Point::Source { file: given.clone(), line: Line::Statement { statement: stated.clone(), near: Some(*line) }, log: log.clone() }, ..spec.clone() },
                            Spec {
                                point:
                                    Point::Source { file: _, line: Line::Number { line: _ } | Line::Statement { statement: _, near: _ }, log: _ }
                                    | Point::Function { function: _ }
                                    | Point::Data { watch: _, reference: _, frame: _, access: _ },
                                condition: _,
                                hit: _,
                            } => spec.clone(),
                        })
                        .collect()
                },
                <[Catch]>::to_vec,
            ),
            Self::Filters { unknown, declared: _ } => called?.rearmed(<[Spec]>::to_vec, |filters| filters.iter().filter(|kept| !unknown.contains(&kept.filter)).cloned().collect()),
            Self::Undeclared { capability } => {
                let kept: fn(&Spec) -> Option<Spec> = match capability {
                    Capability::Conditions => |spec| Some(Spec { condition: None, ..spec.clone() }),
                    Capability::HitCounts => |spec| Some(Spec { hit: None, ..spec.clone() }),
                    Capability::Logpoints => |spec| {
                        Some(match &spec.point {
                            Point::Source { file, line, log: _ } => Spec { point: Point::Source { file: file.clone(), line: line.clone(), log: None }, ..spec.clone() },
                            Point::Function { function: _ } | Point::Data { watch: _, reference: _, frame: _, access: _ } => spec.clone(),
                        })
                    },
                    Capability::FunctionBreakpoints => |spec| (!matches!(spec.point, Point::Function { function: _ })).then(|| spec.clone()),
                    Capability::DataBreakpoints => |spec| (!matches!(spec.point, Point::Data { watch: _, reference: _, frame: _, access: _ })).then(|| spec.clone()),
                    Capability::ExceptionConditions =>
                        return called?.rearmed(<[Spec]>::to_vec, |filters| filters.iter().map(|held| Catch { condition: None, ..held.clone() }).collect()).map(Call::from).map(Next::Call),
                    Capability::SetVariable
                    | Capability::SetExpression
                    | Capability::StepInTargets
                    | Capability::GotoTargets
                    | Capability::RestartFrame
                    | Capability::LoadedSources
                    | Capability::ClipboardContext
                    | Capability::ExceptionInfo => return None,
                };
                called?.rearmed(|specs| specs.iter().filter_map(kept).collect(), <[Catch]>::to_vec)
            }
            Self::Scope { name: _, held: _ } => match called? {
                Called::Read(Read { session, of: Subject::Scopes { thread, frame, scope: _ }, program }) =>
                    Some(Called::Read(Read { session: *session, of: Subject::Scopes { thread: *thread, frame: *frame, scope: None }, program: *program })),
                Called::Read(Read {
                    session: _,
                    of:
                        Subject::Frames { thread: _, start: _, count: _ }
                        | Subject::Value { reference: _, start: _, count: _, depth: _ }
                        | Subject::Threads
                        | Subject::Modules { start: _, count: _, name: _ }
                        | Subject::Sources
                        | Subject::Source { reference: _ }
                        | Subject::Exception { thread: _ }
                        | Subject::Output { since: _ },
                    program: _,
                })
                | Called::Session(_)
                | Called::Breakpoints(_)
                | Called::Resume(_)
                | Called::Evaluate(_) => None,
            },
            Self::Cancelled => called.cloned(),
            Self::Language { target: _ } => return Some(Next::Retry),
            Self::Statement { statement: _, file: _, lines: _ }
            | Self::Shared { reference: _, frames: _ }
            | Self::Target { wanted: _, held: _ }
            | Self::Unmatched { breakpoint: _, held: _ }
            | Self::Named { name: _ }
            | Self::Source { name: _, language: _ }
            | Self::Unsupported { language: _, target: _ }
            | Self::Handshake { limit: _, source: _ }
            | Self::Inspector { pid: _, limit: _, source: _ } => None,
        };
        retried.map(Call::from).map(Next::Call)
    }
}

impl From<Serving> for NEVec<Serving> {
    fn from(value: Serving) -> Self { Self::new(value) }
}

impl From<Serving> for sysexits::ExitCode {
    fn from(value: Serving) -> Self {
        match value {
            Serving::Signals(source) => source.into(),
            Serving::Stdio(source) => source.into(),
            Serving::Router { source: _ } => Self::Software,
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
        async |rasm_cli::Invocation { args: Arguments { folder }, executable: _, styles: _, folders: _, filter: _, parent: _, settings: _, export: _ }| {
            let mut signals = rasm_cli::signals().map_err(Serving::from)?;
            let settings = Settings {
                instructions: Some(
                    concat!(
                        "Every call past session launch and attach names the session id they answered; program indexes the session's programs, 0 the root and higher its children, ",
                        "and defaults to the one that stopped, as thread defaults to its stopped thread.",
                    )
                    .to_owned(),
                ),
                retention: RETENTION.unsigned_abs(),
                always_load: true,
                ..
            };
            let hub = Hub::routed(rasm_mcp::implementation!(), settings, async |routers| Derang::build(&routers, folder.clone())).await.map_err(|source| Serving::Router { source })?;
            hub.stdio(signals.next().map(drop)).await.map_err(Serving::from)?;
            Ok::<_, NEVec<Serving>>(ExitCode::SUCCESS)
        },
    )
}

mod adapter;
mod dap;
mod session;
mod tools;
