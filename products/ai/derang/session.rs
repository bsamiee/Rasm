use core::net::SocketAddr;
use core::pin::pin;
use core::time::Duration;
use core::{fmt, iter, slice};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::error::Report;
use std::io;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use camino::{Utf8Path, Utf8PathBuf};
use dap_types::messages::{Events, OtherEvent, Request as Asked};
use dap_types::requests::{self, Request as _};
use dap_types::{
    AttachRequestArguments, Breakpoint, BreakpointReason, Capabilities, ConfigurationDoneArguments, ContinueArguments, DisconnectArguments, EvaluateArguments, EvaluateArgumentsContext,
    ExceptionInfoArguments, FunctionBreakpoint, InitializeRequestArguments, InitializeRequestArgumentsPathFormat, InvalidatedAreas, LaunchRequestArguments, Module, ModuleEventReason,
    ModulesArguments, NextArguments, OutputEventCategory, PauseArguments, ScopePresentationHint, ScopesArguments, SetBreakpointsArguments, SetExceptionBreakpointsArguments, SetExpressionArguments,
    SetFunctionBreakpointsArguments, SetVariableArguments, Source, SourceBreakpoint, SourcePresentationHint, StackFrame, StackFramePresentationHint, StackTraceArguments,
    StartDebuggingRequestArguments, StartDebuggingRequestArgumentsRequest, StepInArguments, StepOutArguments, StoppedEvent, StoppedEventReason, ThreadsArgument, Variable, VariablesArguments,
};
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, TryStreamExt as _, future, stream};
use itertools::Itertools as _;
use nix::sys::signal::{Signal, kill};
use nix::unistd::Pid;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use process_wrap::tokio::KillOnDrop;
use rasm_mcp::Row;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::net::{TcpStream, lookup_host};
use tokio::process::Command;
use tokio::sync::{OnceCell, watch};
use tokio::time;
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::TaskTracker;

use crate::adapter::{Adapter, LOOPBACK, Language, Liveness, Reach, Target};
use crate::dap::{Connection, Listening, Received};
use crate::tools::{read_call, resume_call};
use crate::{Argument, DerangError, Fault, Reason, listed};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Action {
    #[schemars(description = "Answer the stop held, or wait for the next stop or the exit")]
    Wait,
    #[schemars(description = "Run on, to until where given")]
    Continue,
    Next,
    StepIn,
    StepOut,
    Pause,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Context {
    #[default]
    #[schemars(description = "Evaluate an expression of the program")]
    Watch,
    #[schemars(description = "Run a debugger console command: an lldb command for C, C++, Rust, and Swift (process handle, memory read, image lookup), a console line for the other adapters")]
    Repl,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Of {
    #[default]
    Frames,
    #[schemars(description = "Every scope of frame with its values, or the one scope names")]
    Scopes,
    #[schemars(description = "Children of the value reference names")]
    Value,
    Threads,
    #[schemars(description = "Loaded modules with their symbol status")]
    Modules,
    Exception,
    #[schemars(description = "Program output and adapter lines from line since on")]
    Output,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "kebab-case")]
pub(crate) enum Capability {
    Conditions,
    HitCounts,
    Logpoints,
    FunctionBreakpoints,
    Modules,
    SetVariable,
    SetExpression,
    ExceptionInfo,
    ConfigurationDone,
}

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
enum Binding {
    Pending,
    #[display("bound{}", fmt::from_fn(|formatter| moved.map_or(Ok(()), |line| write!(formatter, ", moved to line {line}"))))]
    Bound {
        moved: Option<u64>,
    },
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub(crate) enum Tracer {
    #[display("compiled")]
    Compiled,
    #[display("pure python")]
    Pure,
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum Request {
    Launch { test: bool },
    Attach { pid: Option<u32> },
}

type Locus = (String, Option<String>);

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME: &str = env!("CARGO_PKG_NAME");
const SHOWN_FRAMES: usize = 5;
const HANDSHAKE: Duration = Duration::from_secs(60);
const QUIT: Duration = Duration::from_secs(3);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum At {
    Statement {
        #[schemars(description = "Text of the line to stop on, or a distinctive part of it, matched against the file as it is now")]
        statement: String,
        #[schemars(description = "Occurrence of statement nearest this line wins when the text occurs more than once")]
        near: Option<u32>,
    },
    Line {
        line: u32,
    },
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Spec {
    #[schemars(description = "Absolute source path, or for Python a source name in angle brackets (<string>, a text block name), which takes line alone")]
    file: String,
    #[serde(flatten)]
    at: At,
    condition: Option<String>,
    #[schemars(description = "Stop on this hit count, in the adapter's syntax (\"3\", \">=5\")")]
    hit: Option<String>,
    #[schemars(description = "Logpoint: print this message, {expression} interpolated, in place of stopping")]
    log: Option<String>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct FunctionSpec {
    name: String,
    condition: Option<String>,
    hit: Option<String>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Location {
    #[schemars(description = "Absolute source path, or for Python a source name in angle brackets")]
    file: String,
    line: u32,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Edit {
    pub(crate) session: Option<u32>,
    #[serde(default)]
    add: Vec<Spec>,
    #[serde(default)]
    remove: Vec<Location>,
    #[schemars(description = "Replaces every function breakpoint")]
    functions: Option<Vec<FunctionSpec>>,
    #[schemars(description = "Replaces the exception filters")]
    exceptions: Option<Vec<String>>,
    #[schemars(description = "Removes every line breakpoint before the rest of the call")]
    #[serde(default)]
    clear: bool,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Resume {
    pub(crate) session: Option<u32>,
    pub(crate) action: Action,
    thread: Option<i64>,
    #[schemars(description = "Program of the session: 0 the root, higher its children; the one that stopped when absent")]
    target: Option<usize>,
    #[schemars(description = "Continue: run to this line")]
    until: Option<Location>,
    #[schemars(range(max = 300), description = "Seconds to wait for the next stop or the exit; default 30 after an action, 60 for wait")]
    pub(crate) wait_seconds: Option<u64>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Read {
    pub(crate) session: Option<u32>,
    #[serde(default)]
    of: Of,
    thread: Option<i64>,
    target: Option<usize>,
    #[schemars(description = "Frame index of the stopped thread, 0 the top")]
    #[serde(default)]
    frame: usize,
    #[schemars(description = "Ref from a snapshot or an earlier read")]
    reference: Option<u64>,
    scope: Option<String>,
    #[schemars(description = "First frame, value, or module")]
    start: Option<u64>,
    #[schemars(description = "Values or modules to read")]
    count: Option<u64>,
    #[schemars(description = "Output: line number to read from, the next value of the last read")]
    #[serde(default)]
    since: u64,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Evaluate {
    pub(crate) session: Option<u32>,
    #[schemars(description = "Expression, console command, or with value the variable name or expression to set")]
    expression: String,
    #[serde(default)]
    context: Context,
    frame: Option<usize>,
    target: Option<usize>,
    #[schemars(description = "Set expression to this value")]
    value: Option<String>,
    #[schemars(description = "With value: ref of the scope or value holding the variable")]
    reference: Option<u64>,
}

#[derive(Debug, Clone)]
pub(crate) enum Phase {
    Starting,
    Running,
    Stopped(Stop),
    Exited { code: Option<u64> },
    Failed(DerangError),
    Detached,
}

#[derive(Debug, Clone)]
pub(crate) struct Stop {
    event: StoppedEvent,
    program: usize,
    sequence: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display)]
pub(crate) enum Place {
    #[display("{_0}")]
    File(Utf8PathBuf),
    #[display("{_0}")]
    Named(String),
}

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display)]
enum Anchor {
    #[display("{_0}:{_1}")]
    Line(Place, u32),
    #[display("{_0}")]
    Function(String),
}

#[derive(Debug, Clone)]
struct Placed {
    anchor: Anchor,
    condition: Option<String>,
    hit: Option<String>,
    log: Option<String>,
    binding: Binding = Binding::Pending,
    message: Option<String> = None,
    stops: u64 = 0,
    ids: BTreeSet<u64> = BTreeSet::new(),
}

#[derive(Debug, Clone, Default)]
pub(crate) struct Registry {
    placed: Vec<Placed>,
    exceptions: Option<Vec<String>>,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct Seen {
    stop: u64,
    output: u64,
    ended: bool,
    previous: Option<(Locus, Vec<Variable>)>,
}

#[derive(Debug, Clone, derive_more::Display)]
pub(crate) enum Left {
    #[display("ended")]
    Ended,
    #[display("{_0}")]
    Live(Liveness),
    #[display("left running")]
    Unwatched,
    #[display("left suspended at its stop by the adapter's death")]
    Suspended,
    #[display("may be left suspended by the adapter's death")]
    Unsure,
    #[display("unread, {}", Report::new(_0))]
    Unread(DerangError),
}

#[derive(Debug, Clone)]
struct Program {
    name: String,
    connection: Connection,
    capabilities: Capabilities,
    initialized: bool,
    origins: BTreeMap<u64, BTreeSet<u64>>,
}

#[derive(Debug, Clone)]
pub(crate) struct Debuggee {
    pub(crate) phase: Phase = Phase::Starting,
    pub(crate) registry: Registry,
    pub(crate) tracer: Option<Tracer> = None,
    stops: u64 = 0,
    pid: Option<u32>,
    exit: Option<u64> = None,
    programs: Vec<Program> = Vec::new(),
    modules: Vec<Module> = Vec::new(),
    announced: Option<SocketAddr> = None,
    adapter: Option<u32> = None,
    progress: Option<String> = None,
    suspended: Option<bool> = None,
}

#[derive(Debug, Default)]
struct Output {
    lines: VecDeque<(u64, bool, String)>,
    next: u64,
    partial: BTreeMap<Option<String>, String>,
}

#[derive(Debug)]
struct Core {
    adapter: Adapter,
    request: Request,
    state: watch::Sender<Debuggee>,
    output: Mutex<Output>,
    left: OnceCell<Left>,
    drained: CancellationToken,
    quit: CancellationToken,
    gone: CancellationToken,
    tracker: TaskTracker,
}

#[derive(Debug, Deserialize)]
struct Configured {
    #[serde(rename = "type")]
    kind: String,
    name: Option<String>,
    connect: Option<Connect>,
}

#[derive(Debug, Deserialize)]
struct Connect {
    host: Option<String>,
    port: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct SystemInfo {
    pydevd: Pydevd,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Pydevd {
    using_cython: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Thrown {
    exception_id: String,
    description: Option<String>,
    details: Option<Details>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Details {
    message: Option<String>,
    type_name: Option<String>,
    stack_trace: Option<String>,
}

impl requests::Request for SystemInfo {
    type Arguments = ();
    type Response = Self;

    const COMMAND: &'static str = "pydevdSystemInfo";
}

impl requests::Request for Thrown {
    type Arguments = ExceptionInfoArguments;
    type Response = Self;

    const COMMAND: &'static str = requests::ExceptionInfo::COMMAND;
}

impl Phase {
    pub(crate) const fn ended(&self) -> bool {
        match self {
            Self::Starting | Self::Running | Self::Stopped(_) => false,
            Self::Exited { code: _ } | Self::Failed(_) | Self::Detached => true,
        }
    }

    const fn stopped(&self) -> Option<&Stop> {
        match self {
            Self::Stopped(stop) => Some(stop),
            Self::Starting | Self::Running | Self::Exited { code: _ } | Self::Failed(_) | Self::Detached => None,
        }
    }

    pub(crate) fn row(&self, key: u32) -> Row {
        let (state, wait) = (Row::new(["state"]), || resume_call([("action", "wait".into()), ("session", key.into())]));
        match self {
            Self::Starting => state.value("starting").call(wait()),
            Self::Running => state.value("running").call(wait()),
            Self::Stopped(Stop { event, program, sequence: _ }) => {
                let reason = (event.reason != StoppedEventReason::Unknown).then(|| spelled(&event.reason)).flatten();
                let facts = iter::chain(reason, event.description.clone()).chain(event.text.clone()).chain(event.thread_id.map(|thread| format!("thread {thread}")));
                state.value("stopped").facts(facts.chain((*program > 0).then(|| format!("program {program}"))).unique())
            }
            Self::Exited { code } => state.value("exited").facts(code.map(|code| format!("code {code}"))),
            Self::Failed(cause) => state.value("failed").facts([Report::new(cause)]),
            Self::Detached => state.value("detached"),
        }
    }
}

impl Place {
    fn of(language: Language, given: String) -> Result<Self, DerangError> {
        match (given.starts_with('<') && given.ends_with('>'), language) {
            (true, Language::Python) => Ok(Self::Named(given)),
            (true, Language::Javascript | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript) =>
                Err(Reason::Unmatched.of(format_args!("source name {given} for {language}"))),
            (false, Language::Javascript | Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript) => Ok(Self::File(given.into())),
        }
    }
}

impl Placed {
    fn of(language: Language, Spec { file: given, at, condition, hit, log }: Spec) -> Result<Self, DerangError> {
        let place = Place::of(language, given)?;
        let line = match (&place, at) {
            (Place::File(_) | Place::Named(_), At::Line { line }) => line,
            (Place::File(file), At::Statement { statement, near }) => {
                let source = fs_err::read_to_string(file).map_err(|source| Reason::Unreadable.by(file, source))?;
                let (wanted, numbered) = (statement.trim(), (1_u32..).zip(source.lines().map(str::trim)).collect_vec());
                let exact = numbered.iter().filter(|(_, line)| *line == wanted).map(|(number, _)| *number).collect_vec();
                let found = if exact.is_empty() { numbered.iter().filter(|(_, line)| line.contains(wanted)).map(|(number, _)| *number).collect_vec() } else { exact };
                match (found.as_slice(), near) {
                    ([only], _) => *only,
                    ([first, ..], Some(near)) => found.iter().copied().min_by_key(|line| line.abs_diff(near)).unwrap_or(*first),
                    ([], _) | ([_, _, ..], None) => return Err(Reason::Unmatched.of(format_args!("statement {wanted} in {file}, lines {}", listed(&found)))),
                }
            }
            (Place::Named(name), At::Statement { statement: _, near: _ }) => return Err(Reason::Unmatched.of(format_args!("statement for {name}, give line"))),
        };
        Ok(Self { anchor: Anchor::Line(place, line), condition, hit, log, .. })
    }

    const fn line(&self) -> Option<(&Place, u32)> {
        match &self.anchor {
            Anchor::Line(place, line) => Some((place, *line)),
            Anchor::Function(_) => None,
        }
    }

    fn needs(&self) -> impl Iterator<Item = Capability> {
        let wanted = [self.line().is_none(), self.condition.is_some(), self.hit.is_some(), self.log.is_some()];
        iter::zip(wanted, [Capability::FunctionBreakpoints, Capability::Conditions, Capability::HitCounts, Capability::Logpoints]).filter_map(|(wanted, capability)| wanted.then_some(capability))
    }

    fn bind(&mut self, answer: Breakpoint) {
        self.ids.extend(answer.id);
        if let (false, Binding::Bound { moved: _ }) = (answer.verified, &self.binding) {
            return;
        }
        let line = self.line().map(|(_, line)| u64::from(line));
        self.binding = match (answer.verified, answer.reason) {
            (true, _) => Binding::Bound { moved: answer.line.filter(|bound| line.is_some_and(|line| *bound != line)) },
            (false, Some(BreakpointReason::Failed)) => Binding::Failed,
            (false, Some(BreakpointReason::Pending) | None) => self.binding.clone(),
        };
        self.message = answer.message.or_else(|| self.message.take());
    }

    fn row(&self, label: &str) -> Row {
        let conditions = [self.condition.as_ref().map(|held| format!("if {held}")), self.hit.as_ref().map(|held| format!("hit {held}")), self.log.as_ref().map(|held| format!("log {held}"))];
        let facts = iter::chain((self.stops > 0).then(|| format!("stopped {} times", self.stops)), self.message.clone()).chain(conditions.into_iter().flatten());
        Row::new([self.line().map_or("function", |_| label).to_owned(), self.anchor.to_string()]).value(&self.binding).facts(facts)
    }
}

impl From<FunctionSpec> for Placed {
    fn from(FunctionSpec { name, condition, hit }: FunctionSpec) -> Self { Self { anchor: Anchor::Function(name), condition, hit, log: None, .. } }
}

impl Registry {
    pub(crate) fn of(language: Language, specs: Vec<Spec>, functions: Vec<FunctionSpec>, exceptions: Option<Vec<String>>) -> Result<Self, DerangError> {
        let lines = specs.into_iter().map(|spec| Placed::of(language, spec)).collect::<Result<Vec<_>, _>>()?;
        Ok(Self { placed: iter::chain(lines, functions.into_iter().map(Placed::from)).collect(), exceptions })
    }

    #[must_use]
    pub(crate) fn reset(self) -> Self { Self { placed: self.placed.into_iter().map(|placed| Placed { binding: Binding::Pending, ids: BTreeSet::new(), ..placed }).collect(), ..self } }

    pub(crate) fn files(&self) -> Vec<Utf8PathBuf> {
        let files = self.places().into_iter().filter_map(|place| match place {
            Place::File(file) => Some(file),
            Place::Named(_) => None,
        });
        files.collect()
    }

    fn places(&self) -> Vec<Place> { self.placed.iter().filter_map(Placed::line).map(|(place, _)| place.clone()).unique().collect() }
}

impl Program {
    fn can(&self, capability: Capability) -> bool {
        let held = &self.capabilities;
        let declared = match capability {
            Capability::Conditions => held.supports_conditional_breakpoints,
            Capability::HitCounts => held.supports_hit_conditional_breakpoints,
            Capability::Logpoints => held.supports_log_points,
            Capability::FunctionBreakpoints => held.supports_function_breakpoints,
            Capability::Modules => held.supports_modules_request,
            Capability::SetVariable => held.supports_set_variable,
            Capability::SetExpression => held.supports_set_expression,
            Capability::ExceptionInfo => held.supports_exception_info_request,
            Capability::ConfigurationDone => held.supports_configuration_done_request,
        };
        declared.unwrap_or_default()
    }

    fn needs(&self, wanted: impl IntoIterator<Item = Capability>) -> Result<(), DerangError> {
        wanted.into_iter().find(|capability| !self.can(*capability)).map_or(Ok(()), |capability| Err(Reason::Undeclared.of(capability)))
    }

    fn filters(&self) -> Vec<String> { self.capabilities.exception_breakpoint_filters.iter().flatten().map(|declared| declared.filter.clone()).collect() }

    fn known(&self, stated: &[String]) -> Result<(), DerangError> {
        let declared = self.filters();
        let unknown = stated.iter().filter(|filter| !declared.contains(filter)).cloned().collect_vec();
        unknown.is_empty().then_some(()).ok_or_else(|| Reason::Unmatched.of(format_args!("filters {}, declared {}", listed(&unknown), listed(&declared))))
    }

    async fn thread(&self, thread: Option<i64>) -> Result<i64, DerangError> {
        match thread {
            Some(thread) => Ok(thread),
            None => self.connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads.first().map(|first| first.id).ok_or_else(|| Reason::Absent.of("thread")),
        }
    }

    async fn frames(&self, thread: Option<i64>, start: u64) -> Result<(Vec<StackFrame>, Option<u64>), DerangError> {
        let thread_id = self.thread(thread).await?;
        let answer = self.connection.request::<requests::StackTrace>(StackTraceArguments { thread_id, start_frame: Some(start), levels: Some(20), format: None }).await?;
        Ok((answer.stack_frames, answer.total_frames))
    }
}

impl Core {
    fn armed(&self, program: &Program, stated: Option<&[String]>) -> Vec<String> {
        let (implied, quiet) = match (self.adapter.language, self.request) {
            (Language::Rust, Request::Launch { test: _ } | Request::Attach { pid: _ }) => (Some("rust_panic"), false),
            (Language::Python, Request::Launch { test: true }) => (Some("userUnhandled"), false),
            (Language::Python, Request::Attach { pid: _ }) => (None, true),
            (Language::Python, Request::Launch { test: false })
            | (Language::Javascript | Language::Dotnet | Language::Cpp | Language::Swift | Language::Extendscript, Request::Launch { test: _ } | Request::Attach { pid: _ }) => (None, false),
        };
        let declared = program.capabilities.exception_breakpoint_filters.iter().flatten().filter(|_| !quiet);
        let armed = declared.filter(|filter| filter.default.unwrap_or_default() || implied == Some(filter.filter.as_str())).map(|filter| filter.filter.clone());
        stated.map_or_else(|| armed.collect(), <[String]>::to_vec)
    }

    fn program(&self, index: usize) -> Result<Program, DerangError> { self.state.borrow().programs.get(index).cloned().ok_or_else(|| Reason::Unknown.of(format_args!("program {index}"))) }

    fn update(&self, index: usize, change: impl FnOnce(&mut Program)) { self.state.send_modify(|held| held.programs.get_mut(index).map_or((), change)) }

    fn shift(&self, next: impl FnOnce(&Debuggee) -> Option<Phase>) -> bool { self.state.send_if_modified(|held| next(held).map(|phase| held.phase = phase).is_some()) }

    fn external(&self, frame: &StackFrame) -> bool {
        let hinted = frame.presentation_hint.is_some_and(|hint| matches!(hint, StackFramePresentationHint::Subtle | StackFramePresentationHint::Label));
        let found = |path: &str| Utf8Path::new(&self.adapter.inward(path)).is_file();
        let readable = |source: &Source| source.source_reference.is_some_and(|reference| reference > 0) || source.path.as_deref().is_some_and(found);
        hinted || frame.source.as_ref().is_none_or(|source| source.presentation_hint == Some(SourcePresentationHint::Deemphasize) || !readable(source))
    }

    async fn modules(&self, program: &Program) -> Result<Vec<Module>, DerangError> {
        if program.can(Capability::Modules) {
            Ok(program.connection.request::<requests::Modules>(ModulesArguments { start_module: None, module_count: None }).await?.modules)
        } else {
            Ok(self.state.borrow().modules.clone())
        }
    }

    fn printed(&self, since: u64, program: bool) -> (Vec<String>, u64, bool) {
        self.output.with_mut(|output| {
            let lines = output.lines.iter().filter(|(index, own, _)| *index >= since && (*own || !program)).map(|(_, _, line)| line.clone()).collect();
            (lines, output.next, output.lines.front().is_some_and(|(first, _, _)| *first > since))
        })
    }

    fn record(&self, label: Option<&str>, program: bool, text: &str) {
        let key = label.map(str::to_owned);
        self.output.with_mut(|output| {
            let mut buffered = iter::chain(output.partial.remove(&key), [text.to_owned()]).collect::<String>();
            let rest = buffered.split_off(buffered.rfind('\n').map_or(0, |at| at.saturating_add(1)));
            let finished = buffered.lines().map(|line| label.map_or_else(|| line.to_owned(), |label| format!("[{label}] {line}"))).collect_vec();
            output.partial.extend((!rest.is_empty()).then_some((key, rest)));
            output.lines.extend(iter::zip(output.next.., finished).map(|(index, line)| (index, program, line)));
            output.next = output.lines.back().map_or(output.next, |(last, _, _)| last.saturating_add(1));
            output.lines.drain(..output.lines.len().saturating_sub(4000)).for_each(drop);
        });
    }

    fn noticed(self: &Arc<Self>, index: usize, event: Events) {
        match event {
            Events::Initialized(declared) => self.update(index, |program| {
                program.initialized = true;
                program.capabilities = program.capabilities.merge(declared.unwrap_or_default());
            }),
            Events::Capabilities(changed) => self.update(index, |program| program.capabilities = program.capabilities.merge(changed.capabilities)),
            Events::Stopped(event) => self.state.send_modify(|held| {
                let hit = event.hit_breakpoint_ids.iter().flatten().map(|id| i128::from(*id)).collect::<BTreeSet<_>>();
                held.registry.placed.iter_mut().filter(|placed| placed.ids.iter().any(|id| hit.contains(&i128::from(*id)))).for_each(|placed| {
                    placed.stops = placed.stops.saturating_add(1);
                    placed.binding = match placed.binding {
                        Binding::Bound { moved } => Binding::Bound { moved },
                        Binding::Pending | Binding::Failed => Binding::Bound { moved: None },
                    };
                });
                held.programs.get_mut(index).into_iter().for_each(|program| program.origins.clear());
                held.stops = held.stops.saturating_add(1);
                held.phase = Phase::Stopped(Stop { event, program: index, sequence: held.stops });
            }),
            Events::Continued(_) => {
                self.shift(|held| held.phase.stopped().is_some_and(|stop| stop.program == index).then_some(Phase::Running));
            }
            Events::Exited(exited) if index == 0 => self.state.send_modify(|held| held.exit = Some(exited.exit_code)),
            Events::Terminated(_) if index == 0 && self.shift(|held| (!held.phase.ended()).then_some(Phase::Exited { code: held.exit })) => self.retire(),
            Events::Output(output) => {
                let label = match &output.category {
                    Some(OutputEventCategory::Telemetry) => return,
                    Some(OutputEventCategory::Stdout) => None,
                    Some(named) => spelled(named),
                    None => Some("console".to_owned()),
                };
                self.record(label.as_deref(), matches!(output.category, Some(OutputEventCategory::Stdout | OutputEventCategory::Stderr)), &output.output);
            }
            Events::Breakpoint(changed) => self.state.send_modify(|held| {
                held.registry.placed.iter_mut().filter(|placed| changed.breakpoint.id.is_some_and(|id| placed.ids.contains(&id))).for_each(|placed| placed.bind(changed.breakpoint.clone()));
            }),
            Events::Module(changed) => self.state.send_modify(|held| {
                held.modules.retain(|module| module.id != changed.module.id);
                held.modules.extend((changed.reason != ModuleEventReason::Removed).then_some(changed.module));
            }),
            Events::Process(process) if index == 0 => match process.system_process_id.map(u32::try_from).transpose() {
                Ok(pid) => self.state.send_modify(|held| held.pid = held.pid.or(pid)),
                Err(error) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter process id out of range"),
            },
            Events::Invalidated(invalidated) => {
                let stale = invalidated.areas.as_deref().is_none_or(|areas| areas.iter().any(|area| matches!(area, InvalidatedAreas::All | InvalidatedAreas::Variables | InvalidatedAreas::Stacks)));
                self.update(index, |program| program.origins.retain(|_, _| !stale));
            }
            Events::ProgressStart(started) =>
                self.state.send_modify(|held| held.progress = Some(started.message.map_or_else(|| started.title.clone(), |message| format!("{}: {message}", started.title)))),
            Events::ProgressUpdate(updated) => self.state.send_modify(|held| held.progress = updated.message.or_else(|| held.progress.take())),
            Events::ProgressEnd(_) => self.state.send_modify(|held| held.progress = None),
            Events::Other(OtherEvent { event, body }) if event == "debugpyAttach" => self.child(StartDebuggingRequestArgumentsRequest::Attach, body),
            Events::Exited(_) | Events::Terminated(_) | Events::Process(_) | Events::Thread(_) | Events::LoadedSource(_) | Events::Memory(_) | Events::Other(_) => {}
        }
    }

    fn asked(self: &Arc<Self>, index: usize, asked: &Asked) {
        let started = asked.arguments.clone().filter(|_| asked.command == requests::StartDebugging::COMMAND).map(serde_path_to_error::deserialize::<_, StartDebuggingRequestArguments>);
        let refusal = match &started {
            Some(Ok(_)) => None,
            Some(Err(undecoded)) => Some(format!("undecodable: {}", Report::new(undecoded))),
            None => Some(format!("{NAME} answers no {}", asked.command)),
        };
        if let Err(error) = self.program(index).and_then(|program| program.connection.respond(asked, refusal)) {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), command = asked.command, "reverse request unanswered");
        }
        if let Some(Ok(StartDebuggingRequestArguments { configuration, request })) = started {
            self.child(request, configuration);
        }
    }

    fn child(self: &Arc<Self>, request: StartDebuggingRequestArgumentsRequest, configuration: Value) {
        let owner = Arc::clone(self);
        self.tracker.spawn(async move {
            let opened = async {
                let Configured { kind: _, name, connect } =
                    serde_path_to_error::deserialize::<_, Configured>(&configuration).map_err(|source| Reason::Unreadable.by("adapter configuration", source))?;
                let stated = match connect {
                    Some(Connect { host, port }) =>
                        lookup_host((host.unwrap_or_else(|| LOOPBACK.to_owned()), port)).await.map_err(|source| Reason::Unreachable.by(format_args!("child address port {port}"), source))?.next(),
                    None => None,
                };
                let address = stated.or_else(|| owner.state.borrow().announced).ok_or_else(|| Reason::Required.of(Argument::Address))?;
                let request = match request {
                    StartDebuggingRequestArgumentsRequest::Launch => Request::Launch { test: false },
                    StartDebuggingRequestArgumentsRequest::Attach => Request::Attach { pid: None },
                };
                let index = owner.listen(dial(address, &owner.tracker).await?, name.unwrap_or_else(|| "child".to_owned()));
                handshake(&owner, index, request, configuration).await
            };
            if let Err(error) = opened.await {
                owner.record(Some(NAME), false, &format!("child failed: {}\n", Report::new(&error)));
            }
        });
    }

    fn listen(self: &Arc<Self>, (connection, listening): (Connection, Listening), name: String) -> usize {
        let mut index = 0;
        self.state.send_modify(|held| {
            index = held.programs.len();
            held.programs.push(Program { name, connection, capabilities: Capabilities::default(), initialized: false, origins: BTreeMap::new() });
        });
        let owner = Arc::clone(self);
        listening(Box::new(move |received| match received {
            Received::Event(event) => owner.noticed(index, *event),
            Received::Asked(asked) => owner.asked(index, &asked),
            Received::Closed(_) if index > 0 => tracing::debug!(index, "child adapter connection closed"),
            Received::Closed(source) => {
                let (attached, stopped) = (matches!(owner.request, Request::Attach { .. }), owner.state.borrow().phase.stopped().is_some());
                owner.state.send_modify(|held| held.suspended = attached.then_some(stopped));
                let target = match (attached, stopped) {
                    (true, true) => "the target left suspended at its stop",
                    (true, false) => "the target may be suspended",
                    (false, true | false) => "adapter connection",
                };
                let died = || Phase::Failed(source.as_ref().map_or_else(|| Reason::Died.of(target), |cause| Reason::Died.by(target, Fault::Io(Arc::clone(cause)))));
                if owner.shift(|held| (!held.phase.ended()).then(died)) {
                    owner.retire();
                }
            }
        }));
        index
    }

    fn retire(self: &Arc<Self>) {
        let owner = Arc::clone(self);
        self.tracker.spawn(async move { owner.release(false).await });
    }

    async fn release(&self, terminate: bool) -> Left { self.left.get_or_init(|| self.released(terminate)).await.clone() }

    async fn released(&self, terminate: bool) -> Left {
        let before = self.state.borrow().clone();
        self.shift(|held| (!held.phase.ended()).then_some(Phase::Detached));
        let (ends, stopped) = (terminate || matches!(self.request, Request::Launch { .. }), before.phase.stopped().and_then(|stop| stop.event.thread_id));
        let (cleared, places) = (Registry { placed: Vec::new(), exceptions: Some(Vec::new()) }, before.registry.places());
        for program in before.programs.iter().rev().filter(|_| !before.phase.ended()) {
            settled("clear breakpoints", QUIT, apply(self, slice::from_ref(program), &cleared, &places)).await;
            if let Some(thread_id) = stopped.filter(|_| !ends) {
                settled("continue", QUIT, program.connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None })).await;
            }
            let disconnect = DisconnectArguments { restart: Some(false), terminate_debuggee: Some(ends), suspend_debuggee: Some(false) };
            settled("disconnect", QUIT, program.connection.request::<requests::Disconnect>(disconnect)).await;
        }
        self.quit.cancel();
        settled("adapter exit", QUIT.saturating_mul(2), self.gone.cancelled().map(Ok)).await;
        let state = async {
            let Some(pid) = before.pid.map_or_else(|| before.adapter.map(Target::child_of).transpose().map(Option::flatten), |pid| Ok(Some(pid)))? else { return Ok(None) };
            let read = match time::timeout(QUIT, Target::settled(pid, |read| read == Liveness::Gone || (!ends && read != Liveness::Stopped))).await {
                Ok(read) => read?,
                Err(time::error::Elapsed { .. }) => Target::liveness(pid)?,
            };
            match (ends, read) {
                (false, Liveness::Stopped) => kill(Pid::from_raw(pid.cast_signed()), Signal::SIGCONT)
                    .map_err(|source| Reason::Refused.by(format_args!("SIGCONT to process {pid}"), source))
                    .and_then(|()| Target::liveness(pid).map(Some)),
                (true, Liveness::Stopped) | (true | false, Liveness::Running | Liveness::Gone) => Ok(Some(read)),
            }
        };
        match (state.await, before.suspended) {
            (Err(error), _) => Left::Unread(error),
            (Ok(Some(Liveness::Gone)), _) => Left::Ended,
            (Ok(None), _) if ends => Left::Ended,
            (Ok(None), _) => Left::Unwatched,
            (Ok(Some(Liveness::Running | Liveness::Stopped)), Some(true)) => Left::Suspended,
            (Ok(Some(Liveness::Running | Liveness::Stopped)), Some(false)) => Left::Unsure,
            (Ok(Some(live @ (Liveness::Running | Liveness::Stopped))), None) => Left::Live(live),
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Session {
    core: Arc<Core>,
    _closing: Arc<DropGuard>,
}

impl Session {
    // --- [LIFECYCLE]

    pub(crate) async fn open(adapter: Adapter, request: Request, configuration: Value, registry: Registry, tracker: &TaskTracker) -> Result<Self, DerangError> {
        let pid = match request {
            Request::Attach { pid } => pid,
            Request::Launch { test: _ } => None,
        };
        let core = Arc::new(Core {
            adapter,
            request,
            state: watch::Sender::new(Debuggee { registry, pid, .. }),
            output: Mutex::default(),
            left: OnceCell::new(),
            drained: CancellationToken::new(),
            quit: CancellationToken::new(),
            gone: CancellationToken::new(),
            tracker: tracker.clone(),
        });
        let (closing, supervised) = (CancellationToken::new(), Arc::clone(&core));
        tracker.spawn(closing.clone().cancelled_owned().then(async move |()| supervised.release(false).await));
        let session = Self { core: Arc::clone(&core), _closing: Arc::new(closing.drop_guard()) };
        let Err(cause) = async { handshake(&core, connect(&core).await?, request, configuration).await }.await else { return Ok(session) };
        core.quit.cancel();
        settled("drain adapter output", QUIT, core.drained.cancelled().map(Ok)).await;
        let lines = core.printed(0, false).0;
        core.shift(|held| (!held.phase.ended()).then(|| Phase::Failed(cause.clone())));
        let printed = lines.iter().format_with("", |line, write| write(&format_args!("\n  {line}")));
        Err(Reason::Unstarted.of(format_args!("{}\n  adapter output:{printed}", Report::new(&cause))))
    }

    pub(crate) async fn release(&self, terminate: bool) -> Left { self.core.release(terminate).await }

    pub(crate) fn state(&self) -> Debuggee { self.core.state.borrow().clone() }

    pub(crate) fn stops(&self) -> u64 { self.core.state.borrow().stops }

    pub(crate) async fn settle(&self, after: Option<u64>, limit: Duration, report: impl Fn(Duration, Option<String>), cancelled: &CancellationToken) -> Phase {
        let ready = |held: &Debuggee| match (&held.phase, after) {
            (Phase::Stopped(stop), Some(after)) => stop.sequence > after,
            (Phase::Stopped(_) | Phase::Exited { code: _ } | Phase::Failed(_) | Phase::Detached, _) => true,
            (Phase::Starting | Phase::Running, _) => false,
        };
        let (mut states, began) = (self.core.state.subscribe(), time::Instant::now());
        let ticks = stream::unfold(time::interval(Duration::from_secs(1)), async |mut ticks| Some((ticks.tick().await, ticks)));
        let reported = ticks.for_each(|_| {
            report(began.elapsed(), self.core.state.borrow().progress.clone());
            core::future::ready(())
        });
        tokio::select! {
            _ = time::timeout(limit, states.wait_for(ready)) => {},
            () = reported => {},
            () = cancelled.cancelled() => {},
        }
        self.core.state.borrow().phase.clone()
    }

    // --- [ANSWERS]

    pub(crate) async fn snapshot(&self, key: u32, seen: &Seen) -> (Vec<Row>, Seen) {
        let held = self.state();
        let (stopped, previous) = match held.phase.stopped() {
            Some(stop) => self.stopped(key, stop, &held, seen).await,
            None => (Vec::new(), seen.previous.clone()),
        };
        let exited = held.registry.placed.iter().filter(|placed| matches!(held.phase, Phase::Exited { .. }) && placed.line().is_some() && placed.log.is_none() && placed.stops == 0);
        let unhit = exited.map(|placed| {
            placed.row(match placed.binding {
                Binding::Bound { moved: _ } => "unhit",
                Binding::Pending | Binding::Failed => "unbound",
            })
        });
        let children = held.programs.iter().enumerate().skip(1).map(|(index, program)| Row::new(["child".to_owned(), index.to_string()]).value(&program.name));
        let (output, next) = self.output(key, seen.output, Row::new(["output"]));
        let rows = iter::once(held.phase.row(key)).chain(stopped).chain(unhit).chain(children).chain(output).collect();
        (rows, Seen { stop: held.stops, output: next, ended: held.phase.ended(), previous })
    }

    pub(crate) fn noticed(&self, key: u32, seen: &Seen) -> (Vec<Row>, Seen) {
        let (held, labels) = (self.state(), vec!["session".to_owned(), key.to_string()]);
        let fresh = held.phase.stopped().map_or_else(|| held.phase.ended() && !seen.ended, |stop| stop.sequence > seen.stop);
        let phase = fresh.then(|| Row { head: labels.clone(), call: held.phase.stopped().map(|_| read_call([("session", key.into())])), ..held.phase.row(key) });
        let (output, next) = self.output(key, seen.output, Row { head: labels, ..Row::default() });
        (phase.into_iter().chain(output).collect(), Seen { stop: held.stops, output: next, ended: held.phase.ended(), ..seen.clone() })
    }

    fn output(&self, key: u32, since: u64, hidden: Row) -> (Vec<Row>, u64) {
        const SHOWN_LINES: usize = 40;
        let (lines, next, _) = self.core.printed(since, false);
        let runs = lines.into_iter().dedup_with_count().collect_vec();
        let skipped = runs.len().saturating_sub(SHOWN_LINES);
        let earlier = (skipped > 0).then(|| hidden.value(format!("{skipped} earlier output lines")).call(read_call([("session", key.into()), ("of", "output".into()), ("since", since.into())])));
        let shown = runs.into_iter().skip(skipped).map(|(times, line)| Row::new(["output"]).value(line).facts((times > 1).then(|| format!("{times} times"))).cut(0));
        (earlier.into_iter().chain(shown).collect(), next)
    }

    async fn stopped(&self, key: u32, stop: &Stop, held: &Debuggee, seen: &Seen) -> (Vec<Row>, Option<(Locus, Vec<Variable>)>) {
        let Some(program) = held.programs.get(stop.program) else { return (Vec::new(), seen.previous.clone()) };
        let thrown = stop.event.thread_id.filter(|_| stop.event.reason == StoppedEventReason::Exception && program.can(Capability::ExceptionInfo));
        let read = try bikeshed Result<_, DerangError> {
            let (frames, total) = program.frames(stop.event.thread_id, 0).await?;
            let focus = frames.iter().position(|frame| !self.core.external(frame)).unwrap_or_default();
            let scopes = future::OptionFuture::from(frames.get(focus).map(|top| self.scopes(stop.program, program, top.id))).await.transpose()?.unwrap_or_default();
            let reference = scopes.into_iter().find(|scope| !scope.expensive).map(|scope| scope.variables_reference).filter(|reference| *reference > 0);
            let locals = future::OptionFuture::from(reference.map(|reference| self.variables(stop.program, program, reference, (None, None)))).await.transpose()?.unwrap_or_default();
            let exception = future::OptionFuture::from(thrown.map(|thread_id| program.connection.request::<Thrown>(ExceptionInfoArguments { thread_id }))).await.transpose()?;
            (frames, total, focus, locals, exception)
        };
        let (frames, total, focus, locals, exception) = match read {
            Ok(read) => read,
            Err(error) => return (vec![Row::new(["stop"]).value("unread").facts([Report::new(error)])], seen.previous.clone()),
        };
        let unsourced = frames.first().filter(|frame| frame.source.as_ref().is_none_or(|source| source.path.is_none())).and_then(|frame| frame.module_id.as_ref());
        let loaded = unsourced.and_then(|id| held.modules.iter().find(|module| &module.id == id)).map(symbols);
        let locus = frames.get(focus).map(|frame| (frame.name.clone(), frame.source.as_ref().and_then(|source| source.path.clone())));
        let repeated = seen.previous.as_ref().filter(|(was, _)| locus.as_ref() == Some(was)).map(|(_, before)| {
            let [earlier, later] = [before.as_slice(), locals.as_slice()].map(|listed| listed.iter().map(|value| (value.name.as_str(), value.value.as_str())).collect::<BTreeMap<_, _>>());
            let changed = earlier.keys().merge(later.keys()).dedup().filter_map(|name| match (earlier.get(name), later.get(name)) {
                (Some(was), Some(now)) if was == now => None,
                (was, now) => Some(Row::new(["changed", name]).value(format!("{} -> {}", was.unwrap_or(&"(none)"), now.unwrap_or(&"(gone)")))),
            });
            let changed = changed.collect_vec();
            let none = changed.is_empty().then(|| Row::new(["changed"]).value("none"));
            changed.into_iter().chain(none).collect_vec()
        });
        let values = repeated.unwrap_or_else(|| locals.iter().take(60).map(|value| variable("local", value).cut(2)).collect());
        let more =
            locals.len().checked_sub(60).filter(|more| *more > 0).map(|more| Row::new(["locals"]).value(format!("{more} more")).call(read_call([("session", key.into()), ("of", "scopes".into())])));
        let rows = exception.iter().flat_map(thrown_rows).chain(self.frame_rows(key, &frames, total, 0, SHOWN_FRAMES)).chain(loaded).chain(values).chain(more).collect();
        (rows, locus.map(|locus| (locus, locals)))
    }

    // --- [BREAKPOINTS]

    pub(crate) async fn breakpoints(&self, Edit { session: _, add, remove, functions, exceptions, clear }: Edit) -> Result<Vec<Row>, DerangError> {
        let (program, language) = (self.current(Some(0))?.0, self.core.adapter.language);
        let added = add.into_iter().map(|spec| Placed::of(language, spec)).collect::<Result<Vec<_>, _>>()?;
        let removed = remove.into_iter().map(|Location { file, line }| Place::of(language, file).map(|place| Anchor::Line(place, line))).collect::<Result<Vec<_>, _>>()?;
        let functions = functions.map(|listed| listed.into_iter().map(Placed::from).collect_vec());
        program.needs(iter::chain(&added, functions.iter().flatten()).flat_map(Placed::needs))?;
        program.known(exceptions.as_deref().unwrap_or_default())?;
        let (before, replacing) = (self.core.state.borrow().registry.places(), functions.is_some());
        let given = iter::chain(removed, added.iter().map(|placed| placed.anchor.clone())).collect_vec();
        self.core.state.send_modify(|held| {
            let kept = if clear { Registry::default() } else { held.registry.clone() };
            let fresh = |placed: &Placed| match &placed.anchor {
                Anchor::Line(_, _) => !given.contains(&placed.anchor),
                Anchor::Function(_) => !replacing,
            };
            held.registry = Registry { placed: kept.placed.into_iter().filter(fresh).chain(added).chain(functions.into_iter().flatten()).collect(), exceptions: exceptions.or(kept.exceptions) };
        });
        let state = self.state();
        apply(&self.core, &state.programs, &state.registry, &iter::chain(before, state.registry.places()).unique().collect_vec()).await?;
        let held = self.state();
        let rows = held.registry.placed.iter().map(|placed| placed.row("breakpoint")).collect_vec();
        let none = rows.is_empty().then(|| Row::new(["breakpoints"]).value("none"));
        let lists = [("exceptions", self.core.armed(&program, held.registry.exceptions.as_deref())), ("filters", program.filters())];
        Ok(rows.into_iter().chain(none).chain(lists.into_iter().filter(|(_, listed)| !listed.is_empty()).map(|(label, listed)| Row::new([label]).value(listed.join(", ")))).collect())
    }

    // --- [EXECUTION]

    pub(crate) async fn resume(&self, Resume { session: _, action, thread, target, until, wait_seconds: _ }: Resume) -> Result<Option<(u64, Option<(Place, u32)>)>, DerangError> {
        let (after, (program, _, stopped)) = (self.stops(), self.current(target)?);
        let idle = match action {
            Action::Wait | Action::Pause => false,
            Action::Continue | Action::Next | Action::StepIn | Action::StepOut => self.core.state.borrow().phase.stopped().is_none(),
        };
        match (action, idle) {
            (Action::Wait, _) => return Ok(Some((after, None))),
            (Action::Continue | Action::Next | Action::StepIn | Action::StepOut, true) => return Ok(None),
            (Action::Continue | Action::Next | Action::StepIn | Action::StepOut | Action::Pause, false) | (Action::Pause, true) => (),
        }
        let until = until.filter(|_| action == Action::Continue).map(|Location { file, line }| Place::of(self.core.adapter.language, file).map(|place| (place, line))).transpose()?;
        let temporary = until.filter(|(place, line)| {
            self.core.state.send_if_modified(|held| {
                let anchor = Anchor::Line(place.clone(), *line);
                let absent = held.registry.placed.iter().all(|placed| placed.anchor != anchor);
                held.registry.placed.extend(absent.then_some(Placed { anchor, condition: None, hit: None, log: None, .. }));
                absent
            })
        });
        if let Some((place, _)) = &temporary {
            let state = self.state();
            apply(&self.core, &state.programs, &state.registry, slice::from_ref(place)).await?;
        }
        let (thread_id, connection) = (program.thread(thread.or(stopped)).await?, &program.connection);
        let resumed = match action {
            Action::Wait => false,
            Action::Continue => connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None }).await.map(|_| true)?,
            Action::Next => connection.request::<requests::Next>(NextArguments { thread_id, single_thread: None, granularity: None }).await.map(|()| true)?,
            Action::StepIn => connection.request::<requests::StepIn>(StepInArguments { thread_id, single_thread: None, target_id: None, granularity: None }).await.map(|()| true)?,
            Action::StepOut => connection.request::<requests::StepOut>(StepOutArguments { thread_id, single_thread: None, granularity: None }).await.map(|()| true)?,
            Action::Pause => connection.request::<requests::Pause>(PauseArguments { thread_id }).await.map(|()| false)?,
        };
        self.core.shift(|held| held.phase.stopped().is_some_and(|stop| resumed && stop.sequence <= after).then_some(Phase::Running));
        Ok(Some((after, temporary)))
    }

    pub(crate) async fn forget(&self, (place, line): (Place, u32)) -> Result<(), DerangError> {
        self.core.state.send_modify(|held| held.registry.placed.retain(|placed| placed.line() != Some((&place, line))));
        let state = self.state();
        apply(&self.core, &state.programs, &state.registry, &[place]).await
    }

    pub(crate) async fn in_program(&self) -> Result<bool, DerangError> {
        let held = self.state();
        let stopped = held.phase.stopped().and_then(|stop| held.programs.get(stop.program).map(|program| (program, stop.event.thread_id)));
        match (self.core.adapter.language, stopped) {
            (Language::Javascript, Some((program, thread))) => Ok(program.frames(thread, 0).await?.0.first().is_some_and(|top| top.source.as_ref().is_some_and(|source| source.path.is_some()))),
            (Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript, _) | (Language::Javascript, None) => Ok(true),
        }
    }

    // --- [INSPECTION]

    pub(crate) async fn read(&self, key: u32, Read { session: _, of, thread, target, frame, reference, scope, start, count, since }: Read) -> Result<Vec<Row>, DerangError> {
        if of == Of::Output {
            let (lines, next, dropped) = self.core.printed(since, false);
            let dropped = dropped.then(|| Row::new(["dropped"]).value("older lines left the kept window"));
            return Ok(lines.into_iter().map(|line| Row::new(["output"]).value(line)).chain([Row::new(["next"]).value(next)]).chain(dropped).collect());
        }
        let (program, index, stopped) = self.current(target)?;
        let (connection, thread, first) = (&program.connection, thread.or(stopped), start.unwrap_or_default());
        Ok(match of {
            Of::Frames => {
                let (frames, total) = program.frames(thread, first).await?;
                self.frame_rows(key, &frames, total, first, frames.len())
            }
            Of::Scopes => {
                let frame_id = program.frames(thread, 0).await?.0.into_iter().nth(frame).ok_or_else(|| Reason::Absent.of(format_args!("frame {frame}")))?.id;
                let scopes = self.scopes(index, &program, frame_id).await?;
                let chosen = scopes.iter().filter(|held| scope.as_ref().is_none_or(|name| &held.name == name)).collect_vec();
                scope
                    .clone()
                    .filter(|_| chosen.is_empty())
                    .map_or(Ok(()), |name| Err(Reason::Unmatched.of(format_args!("scope {name}, scopes {}", listed(&scopes.iter().map(|held| held.name.as_str()).collect_vec())))))?;
                let listed = stream::iter(chosen.into_iter().enumerate()).then(|(position, held)| self.scope(index, &program, held, scope.is_some() || position == 0)).try_collect::<Vec<_>>().await?;
                iter::once(Row::new(["frame"]).value(frame)).chain(listed).collect()
            }
            Of::Value => {
                let reference = reference.ok_or_else(|| Reason::Required.of(Argument::Reference))?;
                self.rescoped(index, &program, reference).await?;
                self.variables(index, &program, reference, (start, count)).await?.iter().map(|held| variable("value", held)).collect()
            }
            Of::Threads => {
                let threads = connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads;
                threads.into_iter().map(|held| Row::new(["thread".to_owned(), held.id.to_string()]).value(held.name).facts((Some(held.id) == stopped).then_some("stopped"))).collect()
            }
            Of::Modules => {
                let listed = self.core.modules(&program).await?;
                listed.iter().skip(first.saturating_cast()).take(count.map_or(usize::MAX, u64::saturating_cast)).map(symbols).collect()
            }
            Of::Exception => thrown_rows(&connection.request::<Thrown>(ExceptionInfoArguments { thread_id: thread.ok_or_else(|| Reason::Absent.of("thread"))? }).await?),
            Of::Output => Vec::new(),
        })
    }

    pub(crate) async fn evaluate(&self, Evaluate { session: _, expression, context, frame, target, value, reference }: Evaluate) -> Result<Vec<Row>, DerangError> {
        let (program, index, stopped) = self.current(target)?;
        let thread = stopped.ok_or_else(|| Reason::Running.of("evaluate"))?;
        let frame_id = program.frames(Some(thread), 0).await?.0.into_iter().nth(frame.unwrap_or_default()).map(|held| held.id);
        let (connection, console, mark) = (&program.connection, value.is_none() && context == Context::Repl, self.core.output.with_mut(|output| output.next));
        let (result, kind, reference, memory) = match (value, reference) {
            (Some(value), Some(reference)) => {
                program.needs([Capability::SetVariable])?;
                self.rescoped(index, &program, reference).await?;
                let set = connection.request::<requests::SetVariable>(SetVariableArguments { variables_reference: reference, name: expression, value, format: None }).await?;
                (set.value, set.type_, set.variables_reference.unwrap_or_default(), set.memory_reference)
            }
            (Some(value), None) => {
                program.needs([Capability::SetExpression])?;
                let set = connection.request::<requests::SetExpression>(SetExpressionArguments { expression, value, frame_id, format: None }).await?;
                (set.value, set.type_, set.variables_reference.unwrap_or_default(), set.memory_reference)
            }
            (None, _) => {
                let (expression, context) = match context {
                    Context::Repl => (format!("{}{expression}", self.core.adapter.language.command_prefix()), EvaluateArgumentsContext::Repl),
                    Context::Watch => (expression, EvaluateArgumentsContext::Watch),
                };
                let answer = connection.request::<requests::Evaluate>(EvaluateArguments { expression, frame_id, line: None, column: None, source: None, context: Some(context), format: None }).await?;
                self.core.update(index, |own| own.origins.entry(answer.variables_reference).or_default().extend(frame_id));
                (answer.result, answer.type_, answer.variables_reference, answer.memory_reference)
            }
        };
        let facts = iter::chain(kind.filter(|kind| !kind.is_empty()).map(|kind| format!("type {kind}")), (reference > 0).then(|| format!("ref {reference}")))
            .chain(memory.map(|held| format!("memory {held}")));
        let printed = self.core.printed(mark, !console).0.into_iter().map(|line| Row::new(["printed"]).value(line));
        Ok(iter::once(Row::new(["result"]).value(result).facts(facts)).chain(printed).collect())
    }

    // --- [HELPERS]

    fn current(&self, target: Option<usize>) -> Result<(Program, usize, Option<i64>), DerangError> {
        let held = self.core.state.borrow();
        let stop = match &held.phase {
            Phase::Failed(cause) => return Err(Reason::Ended.by("session failed", cause.clone())),
            Phase::Exited { code: Some(code) } => return Err(Reason::Ended.of(format_args!("program exited, code {code}"))),
            Phase::Exited { code: None } => return Err(Reason::Ended.of("program exited")),
            Phase::Detached => return Err(Reason::Ended.of("session detached")),
            Phase::Stopped(stop) => Some(stop),
            Phase::Starting | Phase::Running => None,
        };
        let index = target.or_else(|| stop.map(|stop| stop.program)).unwrap_or_else(|| held.programs.len().saturating_sub(1));
        let program = held.programs.get(index).cloned().ok_or_else(|| Reason::Unknown.of(format_args!("program {index}")))?;
        Ok((program, index, stop.filter(|stop| stop.program == index).and_then(|stop| stop.event.thread_id)))
    }

    fn frame_rows(&self, key: u32, frames: &[StackFrame], total: Option<u64>, start: u64, shown: usize) -> Vec<Row> {
        let row = |position: usize, index: u64, frame: &StackFrame| {
            let at = frame.source.as_ref().and_then(|source| source.path.as_deref()).map(|path| format!("{}:{}", self.core.adapter.inward(path), frame.line));
            Row { cut: (position >= SHOWN_FRAMES).then_some(1), ..Row::new(["frame".to_owned(), index.to_string()]).value(&frame.name).facts(at) }
        };
        let runs = iter::zip(start.., frames.iter().take(shown)).enumerate().chunk_by(|(_, (_, frame))| self.core.external(frame));
        let rows = runs.into_iter().flat_map(|(hidden, run)| match (hidden, run.collect_vec().as_slice()) {
            (true, [(_, (first, _)), .., (_, (last, _))]) => vec![Row::new(["frames".to_owned(), format!("{first}-{last}")]).value("external, no source")],
            (true, listed @ ([] | [_])) | (false, listed) => listed.iter().map(|(position, (index, frame))| row(*position, *index, frame)).collect(),
        });
        let end = start.saturating_add(frames.len().min(shown).saturating_cast());
        let more = total.unwrap_or_else(|| start.saturating_add(frames.len().saturating_cast())).checked_sub(end).filter(|more| *more > 0);
        rows.chain(more.map(|more| Row::new(["frames"]).value(format!("{more} more")).call(read_call([("session", key.into()), ("of", "frames".into()), ("start", end.into())])))).collect()
    }

    async fn scopes(&self, index: usize, program: &Program, frame_id: u64) -> Result<Vec<dap_types::Scope>, DerangError> {
        let scopes = program.connection.request::<requests::Scopes>(ScopesArguments { frame_id }).await?.scopes;
        self.core.update(index, |own| scopes.iter().for_each(|scope| own.origins.entry(scope.variables_reference).or_default().extend([frame_id])));
        Ok(scopes)
    }

    async fn scope(&self, index: usize, program: &Program, held: &dap_types::Scope, wanted: bool) -> Result<Row, DerangError> {
        let deferred = held.expensive || held.presentation_hint == Some(ScopePresentationHint::Registers) || held.variables_reference == 0 || !wanted;
        let values = if deferred { Vec::new() } else { self.variables(index, program, held.variables_reference, (None, None)).await? };
        let facts = iter::once(format!("ref {}", held.variables_reference)).chain(deferred.then(|| "read by its ref".to_owned()));
        Ok(Row::new(["scope", held.name.as_str()]).facts(facts).rows(values.iter().map(|value| variable(&held.name.to_lowercase(), value))))
    }

    async fn variables(&self, index: usize, program: &Program, reference: u64, (start, count): (Option<u64>, Option<u64>)) -> Result<Vec<Variable>, DerangError> {
        let listed = program.connection.request::<requests::Variables>(VariablesArguments { variables_reference: reference, filter: None, start, count, format: None }).await?.variables;
        self.core.update(index, |own| {
            let frames = own.origins.get(&reference).cloned().unwrap_or_default();
            listed.iter().filter(|value| value.variables_reference > 0).for_each(|value| own.origins.entry(value.variables_reference).or_default().extend(&frames));
        });
        Ok(listed)
    }

    async fn rescoped(&self, index: usize, program: &Program, reference: u64) -> Result<(), DerangError> {
        let frames = program.origins.get(&reference).cloned().unwrap_or_default();
        let frame_id = match frames.iter().copied().collect_vec() {
            [only] => only,
            [] => return Err(Reason::Expired.of(format_args!("ref {reference}, read at an earlier stop"))),
            [_, _, ..] => return Err(Reason::Unmatched.of(format_args!("ref {reference}, read under {} frames", frames.len()))),
        };
        self.scopes(index, program, frame_id).await.map(drop)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn spelled(value: &impl Serialize) -> Option<String> {
    match serde_json::to_value(value).and_then(String::deserialize) {
        Ok(spelled) => Some(spelled),
        Err(error) => {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter token unspelled");
            None
        }
    }
}

fn variable(label: &str, held: &Variable) -> Row {
    let kind = held.type_.as_ref().filter(|kind| !kind.is_empty()).map(|kind| format!("type {kind}"));
    let facts = iter::chain(kind, (held.variables_reference > 0).then(|| format!("ref {}", held.variables_reference))).chain(held.memory_reference.as_ref().map(|memory| format!("memory {memory}")));
    Row::new([label, held.name.as_str()]).value(&held.value).facts(facts)
}

fn symbols(module: &Module) -> Row {
    let flags = [module.is_optimized.filter(|on| *on).map(|_| "optimized"), module.is_user_code.filter(|on| *on).map(|_| "user code")];
    let facts = iter::chain(&module.symbol_file_path, &module.path).cloned().chain(module.version.clone()).chain(flags.into_iter().flatten().map(str::to_owned));
    Row::new(["module", module.name.as_str()]).value(module.symbol_status.as_deref().unwrap_or("symbols unstated")).facts(facts)
}

fn thrown_rows(thrown: &Thrown) -> Vec<Row> {
    let details = thrown.details.as_ref();
    let head = Row::new(["exception"])
        .value(&thrown.exception_id)
        .facts(iter::chain(&thrown.description, details.and_then(|held| held.message.as_ref())).chain(details.and_then(|held| held.type_name.as_ref())));
    let lines = details.and_then(|held| held.stack_trace.as_deref()).into_iter().flat_map(str::lines).flat_map(|line| line.split("\\n")).map(str::trim);
    let trace = lines.filter(|line| !line.is_empty()).map(|line| Row::new(["trace"]).value(line).cut(1));
    iter::once(head).chain(trace).collect()
}

async fn settled<T>(step: &'static str, limit: Duration, work: impl Future<Output = Result<T, DerangError>>) {
    match time::timeout(limit, work).await {
        Ok(Ok(_)) => (),
        Ok(Err(error)) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), step, "teardown step failed"),
        Err(time::error::Elapsed { .. }) => tracing::debug!(step, "teardown step timed out"),
    }
}

async fn connect(core: &Arc<Core>) -> Result<usize, DerangError> {
    let spawned = |program: &Utf8PathBuf, arguments: &[String]| {
        let mut command = Command::new(program);
        command.args(arguments).current_dir(&core.adapter.environment.folder).env_clear().envs(&core.adapter.environment.variables).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let refused = |source: io::Error| Reason::Unreachable.by(format_args!("adapter {program}"), source);
        let mut child = rasm_process::grouped(command, QUIT).wrap(KillOnDrop).spawn().map_err(refused)?;
        let (stdin, stdout, stderr) = (child.stdin().take(), child.stdout().take(), child.stderr().take());
        core.state.send_modify(|held| held.adapter = child.id());
        let (quit, gone) = (core.quit.clone(), core.gone.clone());
        core.tracker.spawn(async move {
            let waited = match quit.run_until_cancelled(child.wait()).await {
                Some(waited) => waited,
                None => time::timeout(QUIT, child.wait()).await.unwrap_or_else(|elapsed| Err(io::Error::new(io::ErrorKind::TimedOut, elapsed))),
            };
            if let Err(error) = waited {
                tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter unreaped, killed on drop");
            }
            drop(child);
            gone.cancel();
        });
        let (owner, drained) = (Arc::clone(core), core.drained.clone());
        let lines = future::OptionFuture::from(stderr.map(|stderr| rasm_process::tail(stderr, 0, 65_536, move |line: &str| owner.record(Some("adapter"), false, &format!("{line}\n")))));
        core.tracker.spawn(lines.then(async move |_| drained.cancel()));
        stdin.zip(stdout).ok_or_else(|| refused(io::ErrorKind::BrokenPipe.into()))
    };
    let opened = match &core.adapter.reach {
        Reach::Address(address) => {
            core.drained.cancel();
            core.gone.cancel();
            dial(*address, &core.tracker).await?
        }
        Reach::Pipes { program, arguments } => {
            let (stdin, stdout) = spawned(program, arguments)?;
            Connection::open(stdout, stdin, &core.tracker)
        }
        Reach::Announced { program, arguments } => {
            let (_, stdout) = spawned(program, arguments)?;
            let mut printed = stream::try_unfold(BufReader::new(stdout).lines(), async |mut lines| lines.next_line().await.map(|line| line.map(|line| (line, lines)))).boxed();
            let parsed = |line: String| core::future::ready(line.strip_prefix("Debug server listening at ").map(str::parse::<SocketAddr>).transpose().map_err(io::Error::other));
            let unannounced = |source: io::Error| Reason::Unreachable.by(format_args!("adapter {program}"), source);
            let found = time::timeout(HANDSHAKE, printed.by_ref().try_filter_map(parsed).try_next()).await.map_err(|elapsed| unannounced(io::Error::new(io::ErrorKind::TimedOut, elapsed)))?;
            let address = found.map_err(unannounced)?.ok_or_else(|| unannounced(io::ErrorKind::UnexpectedEof.into()))?;
            core.tracker.spawn(printed.try_for_each(|_| core::future::ready(Ok(()))).unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter output unread")));
            core.state.send_modify(|held| held.announced = Some(address));
            dial(address, &core.tracker).await?
        }
    };
    Ok(core.listen(opened, core.adapter.reach.to_string()))
}

async fn dial(address: SocketAddr, tracker: &TaskTracker) -> Result<(Connection, Listening), DerangError> {
    let (reader, writer) = TcpStream::connect(address).await.map_err(|source| Reason::Unreachable.by(address, source))?.into_split();
    Ok(Connection::open(reader, writer, tracker))
}

async fn handshake(core: &Arc<Core>, index: usize, request: Request, configuration: Value) -> Result<(), DerangError> {
    let Configured { kind, name: _, connect: _ } = serde_path_to_error::deserialize::<_, Configured>(&configuration).map_err(|source| Reason::Unreadable.by("adapter configuration", source))?;
    let opened = core.program(index)?;
    let initialize = InitializeRequestArguments {
        client_id: Some(NAME.to_owned()),
        client_name: Some(NAME.to_owned()),
        adapter_id: kind,
        locale: None,
        lines_start_at1: Some(true),
        columns_start_at1: Some(true),
        path_format: Some(InitializeRequestArgumentsPathFormat::Path),
        supports_variable_type: Some(true),
        supports_variable_paging: Some(true),
        supports_run_in_terminal_request: Some(false),
        supports_memory_references: Some(true),
        supports_progress_reporting: Some(true),
        supports_invalidated_event: Some(true),
        supports_memory_event: Some(false),
        supports_args_can_be_interpreted_by_shell: Some(false),
        supports_start_debugging_request: Some(true),
        supports_ansistyling: Some(false),
    };
    let declared = opened.connection.request::<requests::Initialize>(initialize).await?;
    opened.connection.declare(&declared);
    core.update(index, |own| own.capabilities = own.capabilities.merge(declared));
    let (program, registry) = (core.program(index)?, core.state.borrow().registry.clone());
    program.needs(registry.placed.iter().flat_map(Placed::needs))?;
    let started = match request {
        Request::Launch { test: _ } => program.connection.request::<requests::Launch>(LaunchRequestArguments { raw: configuration }).boxed(),
        Request::Attach { pid: _ } => program.connection.request::<requests::Attach>(AttachRequestArguments { raw: configuration }).boxed(),
    };
    let configured = async {
        let mut states = core.state.subscribe();
        let waited = time::timeout(HANDSHAKE, states.wait_for(|held| held.programs.get(index).is_some_and(|own| own.initialized))).await;
        waited
            .map_err(|elapsed| Reason::Timeout.by(format_args!("initialized, {} s", HANDSHAKE.as_secs()), elapsed))?
            .map(drop)
            .map_err(|watch::error::RecvError { .. }| Reason::Died.of("adapter connection"))?;
        let ready = core.program(index)?;
        ready.known(registry.exceptions.as_deref().unwrap_or_default())?;
        apply(core, slice::from_ref(&ready), &registry, &registry.places()).await?;
        if ready.can(Capability::ConfigurationDone) {
            ready.connection.request::<requests::ConfigurationDone>(ConfigurationDoneArguments {}).await?;
        }
        Ok::<_, DerangError>(ready)
    };
    let (mut started, mut configured) = (pin!(started), pin!(configured));
    let ready = tokio::select! {
        answered = &mut started => {
            answered?;
            configured.await?
        }
        ready = &mut configured => {
            let ready = ready?;
            started.await?;
            ready
        }
    };
    core.shift(|held| matches!(held.phase, Phase::Starting).then_some(Phase::Running));
    let native = core.adapter.language.native() && matches!(request, Request::Attach { pid: Some(_) });
    if native && core.modules(&ready).await?.iter().any(|module| ["libcoreclr", "libmonosgen"].iter().any(|library| module.name.starts_with(library))) {
        let expression = format!("{}process handle SIGUSR1 --pass true --stop false --notify false", core.adapter.language.command_prefix());
        let handled = EvaluateArguments { expression, frame_id: None, line: None, column: None, source: None, context: Some(EvaluateArgumentsContext::Repl), format: None };
        ready.connection.request::<requests::Evaluate>(handled).await?;
    }
    if core.adapter.language == Language::Python && index == 0 {
        let SystemInfo { pydevd: Pydevd { using_cython } } = ready.connection.request::<SystemInfo>(()).await?;
        core.state.send_modify(|held| held.tracer = Some(if using_cython { Tracer::Compiled } else { Tracer::Pure }));
    }
    Ok(())
}

async fn apply(core: &Core, programs: &[Program], registry: &Registry, places: &[Place]) -> Result<(), DerangError> {
    let sources = stream::iter(places).then(async |place| match place {
        Place::File(file) => Ok::<_, DerangError>((place, file.file_name().map(str::to_owned), core.adapter.outward(file).await?)),
        Place::Named(name) => Ok((place, Some(name.clone()), name.clone())),
    });
    let sources = sources.try_collect::<Vec<_>>().await?;
    for program in programs {
        for (place, name, path) in &sources {
            let breakpoints = registry.placed.iter().filter_map(|placed| {
                let (_, line) = placed.line().filter(|(at, _)| *at == *place)?;
                Some(SourceBreakpoint { line: u64::from(line), column: None, condition: placed.condition.clone(), hit_condition: placed.hit.clone(), log_message: placed.log.clone(), mode: None })
            });
            let source = Source { name: name.clone(), path: Some(path.clone()), source_reference: None, presentation_hint: None, origin: None, sources: None, adapter_data: None, checksums: None };
            let asked = SetBreakpointsArguments { source, breakpoints: Some(breakpoints.collect()), lines: None, source_modified: Some(false) };
            let bound = program.connection.request::<requests::SetBreakpoints>(asked).await?.breakpoints;
            core.state.send_modify(|held| {
                let lined = held.registry.placed.iter_mut().filter(|placed| placed.line().is_some_and(|(at, _)| at == *place));
                iter::zip(lined, bound).for_each(|(placed, answer)| placed.bind(answer));
            });
        }
        if program.can(Capability::FunctionBreakpoints) {
            let functions = registry.placed.iter().filter_map(|placed| match &placed.anchor {
                Anchor::Function(name) => Some(FunctionBreakpoint { name: name.clone(), condition: placed.condition.clone(), hit_condition: placed.hit.clone() }),
                Anchor::Line(_, _) => None,
            });
            let answers = program.connection.request::<requests::SetFunctionBreakpoints>(SetFunctionBreakpointsArguments { breakpoints: functions.collect() }).await?.breakpoints;
            core.state.send_modify(|held| {
                let named = held.registry.placed.iter_mut().filter(|placed| placed.line().is_none());
                iter::zip(named, answers).for_each(|(placed, answer)| placed.bind(Breakpoint { verified: false, ..answer }));
            });
        }
        if !program.filters().is_empty() {
            let filters = core.armed(program, registry.exceptions.as_deref());
            program.connection.request::<requests::SetExceptionBreakpoints>(SetExceptionBreakpointsArguments { filters, filter_options: None, exception_options: None }).await?;
        }
    }
    Ok(())
}
