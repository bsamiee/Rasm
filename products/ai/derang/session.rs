use core::net::SocketAddr;
use core::num::NonZero;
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
    AttachRequestArguments, Breakpoint, BreakpointEvent, BreakpointEventReason, BreakpointReason, Capabilities, ConfigurationDoneArguments, ContinueArguments, DisconnectArguments, EvaluateArguments,
    EvaluateArgumentsContext, ExceptionInfoArguments, FunctionBreakpoint, InitializeRequestArguments, InitializeRequestArgumentsPathFormat, InvalidatedAreas, LaunchRequestArguments, Module,
    ModuleEventReason, ModulesArguments, NextArguments, OutputEventCategory, PauseArguments, Scope, ScopePresentationHint, ScopesArguments, SetBreakpointsArguments, SetExceptionBreakpointsArguments,
    SetExpressionArguments, SetFunctionBreakpointsArguments, SetVariableArguments, Source, SourceBreakpoint, SourcePresentationHint, StackFrame, StackFramePresentationHint, StackTraceArguments,
    StartDebuggingRequestArguments, StartDebuggingRequestArgumentsRequest, StepInArguments, StepOutArguments, StoppedEvent, StoppedEventReason, ThreadsArgument, Variable, VariablesArguments,
};
use futures::future::OptionFuture;
use futures::stream::BoxStream;
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use nix::sys::signal::{Signal, kill};
use nix::unistd::Pid;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use process_wrap::tokio::KillOnDrop;
use rasm_mcp::Row;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::net::{TcpStream, lookup_host};
use tokio::process::{ChildStdin, ChildStdout, Command};
use tokio::sync::{Mutex as AsyncMutex, OnceCell, watch};
use tokio::time;
use tokio_stream::wrappers::{IntervalStream, LinesStream};
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::TaskTracker;

use crate::adapter::{Adapter, Feature, GRACE, LOOPBACK, Language, Liveness, Reach, Target};
use crate::dap::{Connection, Received};
use crate::tools::{Action, Attached, BreakpointOptions, Context, Derang, Edit, Evaluate, Form, FunctionSpec, Of, Opened, Read, Resume, Spec, Start, followed};
use crate::{DerangError, Fault, Retry};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "kebab-case")]
pub(crate) enum Capability {
    Conditions,
    HitCounts,
    Logpoints,
    FunctionBreakpoints,
    SetVariable,
    SetExpression,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub(crate) enum Stranded {
    #[display("left suspended at its stop")]
    Held,
    #[display("may be left suspended")]
    Unsure,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME: &str = env!("CARGO_PKG_NAME");
const HANDSHAKE: Duration = Duration::from_secs(60);
const SHOWN_FRAMES: usize = 5;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) enum Phase {
    Starting,
    Running,
    Stopped(Stop),
    Exited { code: Option<u64> },
    Failed(Arc<DerangError>),
    Detached,
}

#[derive(Debug, Clone)]
pub(crate) struct Stop {
    event: StoppedEvent,
    program: usize,
    sequence: u64,
}

#[derive(Debug, Clone, derive_more::Display)]
pub(crate) enum Left {
    #[display("ended")]
    Ended,
    Live(Liveness),
    #[display("left running")]
    Unwatched,
    #[display("{_0} by the adapter's death")]
    Stranded(Stranded),
    #[display("unread, {}", Report::new(_0))]
    Unread(Arc<DerangError>),
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display)]
pub(crate) enum Place {
    File(Utf8PathBuf),
    Named(String),
}

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display)]
enum Anchor {
    #[display("{_0}:{_1}")]
    Line(Place, u32),
    Function(String),
}

#[derive(Debug, derive_more::Display)]
#[display(rename_all = "lowercase")]
enum Binding {
    Pending,
    #[display("bound{}", fmt::from_fn(|formatter| moved.map_or(Ok(()), |line| write!(formatter, ", moved to line {line}"))))]
    Bound {
        moved: Option<u64>,
    },
    Failed,
}

#[derive(Debug, Clone)]
struct Placed {
    anchor: Anchor,
    condition: Option<String> = None,
    hit: Option<String> = None,
    log: Option<String> = None,
    stops: u64 = 0,
    bindings: BTreeMap<usize, Breakpoint> = BTreeMap::new(),
}

#[derive(Debug, Clone, Default)]
pub(crate) struct Registry {
    placed: Vec<Placed>,
    exceptions: Option<Vec<String>>,
}

#[derive(Debug, Clone, Copy)]
struct BreakpointChanges<'places> {
    places: &'places [Place],
    functions: bool = false,
    exceptions: bool = false,
}

#[derive(Debug)]
pub(crate) struct TemporaryBreakpoint {
    program: usize,
    place: Place,
    line: u32,
    previous: Option<Placed>,
}

#[derive(Debug, Clone)]
struct Seen {
    stop: u64 = 0,
    output: u64 = 0,
    ended: bool = false,
    previous: Option<Visited> = None,
}

#[derive(Debug, Clone)]
struct Visited {
    name: String,
    path: Option<String>,
    locals: Vec<Variable>,
}

#[derive(Debug)]
struct Printed {
    lines: Vec<String>,
    next: u64,
    dropped: bool,
}

#[derive(Debug, Clone)]
pub(crate) struct Debuggee {
    pub(crate) phase: Phase = Phase::Starting,
    pub(crate) registry: Registry,
    pub(crate) tracer: Option<Pydevd> = None,
    stops: u64 = 0,
    programs: Vec<Program> = Vec::new(),
    progress: Option<String> = None,
    pid: Option<u32>,
    exit: Option<u64> = None,
    modules: Vec<Module> = Vec::new(),
    announced: Option<SocketAddr> = None,
    adapter: Option<u32> = None,
    stranded: Option<Stranded> = None,
    seen: Seen = Seen { .. },
}

#[derive(Debug, Clone)]
struct Program {
    name: String,
    connection: Connection,
    capabilities: Capabilities,
    initialized: bool = false,
    origins: BTreeMap<u64, BTreeSet<u64>> = BTreeMap::new(),
    edits: Arc<AsyncMutex<()>>,
}

#[derive(Debug)]
struct Line {
    index: u64,
    own: bool,
    text: String,
}

#[derive(Debug, Default)]
struct Output {
    lines: VecDeque<Line>,
    next: u64,
    partial: BTreeMap<Option<String>, String>,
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

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Pydevd {
    pub(crate) using_cython: bool,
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

impl Place {
    fn of(language: Language, given: &str) -> Result<Self, DerangError> {
        match (given.starts_with('<') && given.ends_with('>'), language.profile().has(Feature::Named)) {
            (true, true) => Ok(Self::Named(given.to_owned())),
            (true, false) => Err(Retry::Source { name: given.to_owned(), language }.into()),
            (false, _) => Ok(Self::File(given.into())),
        }
    }
}

impl Placed {
    fn of(language: Language, spec: &Spec) -> Result<Self, DerangError> {
        let BreakpointOptions { file: given, condition, hit, log } = match spec {
            Spec::Statement { options, statement: _, near: _ } | Spec::Line { options, line: _ } => options,
        };
        let place = Place::of(language, given)?;
        let line = match (&place, spec) {
            (Place::File(_) | Place::Named(_), Spec::Line { options: _, line }) => *line,
            (Place::File(file), Spec::Statement { options: _, statement, near }) => {
                let source = fs_err::read_to_string(file)?;
                let wanted = statement.trim();
                let (exact, partial): (Vec<_>, Vec<_>) = iter::zip(1_u32.., source.lines().map(str::trim))
                    .filter(|(_, line)| line.contains(wanted))
                    .partition_map(|(number, line)| if line == wanted { Either::Left(number) } else { Either::Right(number) });
                let found = if exact.is_empty() { partial } else { exact };
                match (found.as_slice(), near) {
                    ([only], _) => *only,
                    ([first, _, ..], Some(near)) => found.iter().copied().min_by_key(|line| line.abs_diff(*near)).unwrap_or(*first),
                    ([], _) | ([_, _, ..], None) => return Err(Retry::Statement { statement: wanted.to_owned(), file: file.clone(), lines: found }.into()),
                }
            }
            (Place::Named(name), Spec::Statement { options: _, statement: _, near: _ }) => return Err(Retry::Named { name: name.clone() }.into()),
        };
        Ok(Self { anchor: Anchor::Line(place, line), condition: condition.clone(), hit: hit.clone(), log: log.clone(), .. })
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

    fn binding(&self) -> (Binding, Option<&str>) {
        let best = self.bindings.values().max_by_key(|answer| (answer.verified, answer.reason != Some(BreakpointReason::Failed)));
        match best {
            Some(answer) if answer.verified => {
                let moved = answer.line.filter(|bound| self.line().is_some_and(|(_, line)| u64::from(line) != *bound));
                (Binding::Bound { moved }, answer.message.as_deref())
            }
            Some(answer) if answer.reason == Some(BreakpointReason::Failed) => (Binding::Failed, answer.message.as_deref()),
            Some(answer) => (Binding::Pending, answer.message.as_deref()),
            None => (Binding::Pending, None),
        }
    }

    fn stopped(&mut self, index: usize, hit: &[i64]) {
        if let Some(answer) = self.bindings.get_mut(&index)
            && answer.id.and_then(|id| i64::try_from(id).ok()).is_some_and(|id| hit.contains(&id))
        {
            answer.verified = true;
            self.stops = self.stops.saturating_add(1);
        }
    }

    fn changed(&mut self, index: usize, event: &BreakpointEvent) {
        let Some(id) = event.breakpoint.id else { return };
        if self.bindings.get(&index).is_some_and(|answer| answer.id == Some(id)) {
            match event.reason {
                BreakpointEventReason::Removed => drop(self.bindings.remove(&index)),
                _ => drop(self.bindings.insert(index, event.breakpoint.clone())),
            }
        }
    }

    fn row(&self, label: &str) -> Row {
        let conditions = [self.condition.as_ref().map(|held| format!("if {held}")), self.hit.as_ref().map(|held| format!("hit {held}")), self.log.as_ref().map(|held| format!("log {held}"))];
        let (binding, message) = self.binding();
        let facts = iter::chain((self.stops > 0).then(|| format!("stopped {} times", self.stops)), message.map(str::to_owned)).chain(conditions.into_iter().flatten());
        Row::new([self.line().map_or("function", |_| label).to_owned(), self.anchor.to_string()]).value(binding).facts(facts)
    }
}

impl From<FunctionSpec> for Placed {
    fn from(FunctionSpec { name, condition, hit }: FunctionSpec) -> Self { Self { anchor: Anchor::Function(name), condition, hit, .. } }
}

impl Registry {
    pub(crate) fn of<T>(start: &Start<T>) -> Result<Self, DerangError> {
        let lines = start.breakpoints.iter().map(|spec| Placed::of(start.language, spec)).collect::<Result<Vec<_>, _>>()?;
        Ok(Self { placed: iter::chain(lines, start.functions.iter().cloned().map(Placed::from)).collect(), exceptions: start.exceptions.clone() })
    }

    #[must_use]
    pub(crate) fn reset(mut self) -> Self {
        self.placed.iter_mut().for_each(|placed| placed.bindings.clear());
        self
    }

    #[must_use]
    fn edited(mut self, clear: bool, removed: &[Anchor], added: Vec<Placed>, functions: Option<Vec<Placed>>, exceptions: Option<Vec<String>>) -> Self {
        let replacing = functions.is_some();
        let fresh = |placed: &Placed| match &placed.anchor {
            Anchor::Line(_, _) => !clear && !removed.contains(&placed.anchor) && !added.iter().any(|new| new.anchor == placed.anchor),
            Anchor::Function(_) => !replacing,
        };
        self.placed.retain(fresh);
        self.placed.extend(iter::chain(added, functions.into_iter().flatten()));
        Self { exceptions: exceptions.or(self.exceptions), ..self }
    }

    fn bound<'requested>(&mut self, index: usize, requested: impl Iterator<Item = &'requested Placed>, answers: Vec<Breakpoint>) {
        for (request, answer) in iter::zip(requested, answers) {
            let matching = self.placed.iter_mut().find(|placed| placed.anchor == request.anchor && placed.condition == request.condition && placed.hit == request.hit && placed.log == request.log);
            if let Some(placed) = matching {
                placed.bindings.insert(index, answer);
            }
        }
    }

    fn temporary(&mut self, program: usize, place: Place, line: u32) -> Option<TemporaryBreakpoint> {
        let anchor = Anchor::Line(place.clone(), line);
        let previous = match self.placed.iter_mut().find(|item| item.anchor == anchor) {
            Some(item) if item.condition.is_none() && item.hit.is_none() && item.log.is_none() => return None,
            Some(item) => Some(core::mem::replace(item, Placed { anchor, .. })),
            None => {
                self.placed.push(Placed { anchor, .. });
                None
            }
        };
        Some(TemporaryBreakpoint { program, place, line, previous })
    }

    pub(crate) fn places(&self) -> Vec<Place> { self.placed.iter().filter_map(Placed::line).map(|(place, _)| place.clone()).unique().collect() }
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
        let state = Row::new(["state"]);
        let waited = || followed(Derang::resume_tool_attr, &Resume { action: Action::Wait, session: Some(key), .. });
        match self {
            Self::Starting => Row { call: waited(), ..state.value("starting") },
            Self::Running => Row { call: waited(), ..state.value("running") },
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

impl Program {
    fn can(&self, capability: Capability) -> bool {
        let held = &self.capabilities;
        let declared = match capability {
            Capability::Conditions => held.supports_conditional_breakpoints,
            Capability::HitCounts => held.supports_hit_conditional_breakpoints,
            Capability::Logpoints => held.supports_log_points,
            Capability::FunctionBreakpoints => held.supports_function_breakpoints,
            Capability::SetVariable => held.supports_set_variable,
            Capability::SetExpression => held.supports_set_expression,
        };
        declared.unwrap_or_default()
    }

    fn needs(&self, wanted: impl IntoIterator<Item = Capability>) -> Result<(), DerangError> {
        wanted.into_iter().find(|capability| !self.can(*capability)).map_or(Ok(()), |capability| Err(Retry::Undeclared { capability }.into()))
    }

    fn filters(&self) -> Vec<String> { self.capabilities.exception_breakpoint_filters.iter().flatten().map(|declared| declared.filter.clone()).collect() }

    fn known(&self, stated: &[String]) -> Result<(), DerangError> {
        let declared = self.filters();
        let unknown = stated.iter().filter(|filter| !declared.contains(filter)).cloned().collect_vec();
        unknown.is_empty().then_some(()).ok_or_else(|| Retry::Filters { unknown, declared }.into())
    }

    async fn thread(&self, thread: Option<i64>) -> Result<i64, DerangError> {
        match thread {
            Some(thread) => Ok(thread),
            None => self.connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads.first().map(|first| first.id).ok_or(DerangError::Thread),
        }
    }

    async fn frames(&self, thread: Option<i64>, start: u64) -> Result<(Vec<StackFrame>, Option<u64>), DerangError> {
        let thread_id = self.thread(thread).await?;
        let answer = self.connection.request::<requests::StackTrace>(StackTraceArguments { thread_id, start_frame: Some(start), levels: Some(20), format: None }).await?;
        Ok((answer.stack_frames, answer.total_frames))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Core {
    pub(crate) started: Start<Opened>,
    adapter: Adapter,
    state: watch::Sender<Debuggee>,
    output: Mutex<Output>,
    left: OnceCell<Left>,
    drained: CancellationToken,
    quit: CancellationToken,
    gone: CancellationToken,
    tracker: TaskTracker,
}

#[derive(Debug, Clone, derive_more::Deref)]
pub(crate) struct Session {
    #[deref]
    core: Arc<Core>,
    _closing: Arc<DropGuard>,
}

impl Core {
    // --- [STATE]

    pub(crate) fn debuggee(&self) -> Debuggee { self.state.borrow().clone() }

    pub(crate) fn stops(&self) -> u64 { self.state.borrow().stops }

    fn program(&self, index: usize) -> Result<Program, DerangError> { self.state.borrow().programs.get(index).cloned().ok_or_else(|| Fault::Program { index }.into()) }

    fn update(&self, index: usize, change: impl FnOnce(&mut Program)) { self.state.send_modify(|held| held.programs.get_mut(index).map_or((), change)) }

    fn shift(&self, next: impl FnOnce(&Debuggee) -> Option<Phase>) -> bool { self.state.send_if_modified(|held| next(held).map(|phase| held.phase = phase).is_some()) }

    fn armed(&self, program: &Program, stated: Option<&[String]>) -> Vec<String> {
        let declared = program.capabilities.exception_breakpoint_filters.iter().flatten();
        stated.map_or_else(|| declared.filter(|filter| self.adapter.language.arms(&self.started.target, filter)).map(|filter| filter.filter.clone()).collect(), <[String]>::to_vec)
    }

    fn external(&self, frame: &StackFrame) -> bool {
        let hinted = frame.presentation_hint.is_some_and(|hint| matches!(hint, StackFramePresentationHint::Subtle | StackFramePresentationHint::Label));
        let found = |path: &str| Utf8Path::new(&self.adapter.inward(path)).is_file();
        let readable = |source: &Source| source.source_reference.is_some_and(|reference| reference > 0) || source.path.as_deref().is_some_and(found);
        hinted || frame.source.as_ref().is_none_or(|source| source.presentation_hint == Some(SourcePresentationHint::Deemphasize) || !readable(source))
    }

    async fn modules(&self, program: &Program) -> Result<Vec<Module>, DerangError> {
        if program.capabilities.supports_modules_request.unwrap_or_default() {
            Ok(program.connection.request::<requests::Modules>(ModulesArguments { start_module: None, module_count: None }).await?.modules)
        } else {
            Ok(self.state.borrow().modules.clone())
        }
    }

    fn printed(&self, since: u64, own: bool) -> Printed {
        self.output.with_mut(|output| {
            let lines = output.lines.iter().filter(|line| line.index >= since && (line.own || !own)).map(|line| line.text.clone()).collect();
            Printed { lines, next: output.next, dropped: output.lines.front().is_some_and(|first| first.index > since) }
        })
    }

    fn record(&self, label: Option<&str>, own: bool, text: &str) {
        const KEPT: usize = 4000;
        let key = label.map(str::to_owned);
        self.output.with_mut(|output| {
            let mut buffered = iter::chain(output.partial.remove(&key), [text.to_owned()]).collect::<String>();
            let rest = buffered.split_off(buffered.rfind('\n').map_or(0, |at| at.saturating_add(1)));
            let finished = buffered.lines().map(|line| label.map_or_else(|| line.to_owned(), |label| format!("[{label}] {line}"))).collect_vec();
            output.partial.extend((!rest.is_empty()).then_some((key, rest)));
            output.lines.extend(iter::zip(output.next.., finished).map(|(index, line)| Line { index, own, text: line }));
            output.next = output.lines.back().map_or(output.next, |last| last.index.saturating_add(1));
            output.lines.retain_back(KEPT);
        });
    }

    // --- [EVENTS]

    fn noticed(self: &Arc<Self>, index: usize, event: Events) {
        match event {
            Events::Initialized(declared) => self.update(index, |program| {
                program.initialized = true;
                program.capabilities = program.capabilities.merge(declared.unwrap_or_default());
            }),
            Events::Capabilities(changed) => self.update(index, |program| program.capabilities = program.capabilities.merge(changed.capabilities)),
            Events::Stopped(event) => self.state.send_modify(|held| {
                let hit = event.hit_breakpoint_ids.as_deref().unwrap_or_default();
                held.registry.placed.iter_mut().for_each(|placed| placed.stopped(index, hit));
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
            Events::Breakpoint(changed) => self.state.send_modify(|held| held.registry.placed.iter_mut().for_each(|placed| placed.changed(index, &changed))),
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
                let Configured { kind: _, name, connect } = serde_path_to_error::deserialize(&configuration).map_err(|source| Fault::Configuration { source })?;
                let stated = match connect {
                    Some(Connect { host, port }) => lookup_host((host.unwrap_or_else(|| LOOPBACK.to_owned()), port)).await.map_err(|source| Fault::Lookup { port, source })?.next(),
                    None => None,
                };
                let address = stated.or_else(|| owner.state.borrow().announced).ok_or(Fault::Unaddressed)?;
                let (connection, received) = dial(address, &owner.tracker).await?;
                let index = owner.listen(connection, received, name.unwrap_or_else(|| "child".to_owned()));
                owner.handshake(index, request, configuration).await
            };
            let Err(error) = opened.await else { return };
            let failed = Arc::new(error);
            if !owner.shift(|held| matches!(held.phase, Phase::Starting).then(|| Phase::Failed(Arc::clone(&failed)))) {
                owner.record(Some(NAME), false, &format!("child failed: {}\n", Report::new(&failed)));
            }
        });
    }

    fn listen(self: &Arc<Self>, connection: Connection, received: BoxStream<'static, Received>, name: String) -> usize {
        let mut index = 0;
        self.state.send_modify(|held| {
            index = held.programs.len();
            held.programs.push(Program { name, connection, capabilities: Capabilities::default(), edits: Arc::default(), .. });
        });
        let owner = Arc::clone(self);
        self.tracker.spawn(received.for_each(move |item| {
            owner.received(index, item);
            core::future::ready(())
        }));
        index
    }

    fn received(self: &Arc<Self>, index: usize, item: Received) {
        match item {
            Received::Event(event) => self.noticed(index, *event),
            Received::Asked(asked) => self.asked(index, &asked),
            Received::Closed(_) if index > 0 => tracing::debug!(index, "child adapter connection closed"),
            Received::Closed(source) => {
                let stopped = self.state.borrow().phase.stopped().is_some();
                let stranded = matches!(self.started.target, Opened::Attach(_)).then_some(if stopped { Stranded::Held } else { Stranded::Unsure });
                self.state.send_modify(|held| held.stranded = stranded);
                if self.shift(|held| (!held.phase.ended()).then(|| Phase::Failed(Arc::new(DerangError::Died { stranded, source })))) {
                    self.retire();
                }
            }
        }
    }

    // --- [LIFECYCLE]

    fn retire(self: &Arc<Self>) {
        let owner = Arc::clone(self);
        self.tracker.spawn(async move { owner.release(false).await });
    }

    pub(crate) async fn release(&self, terminate: bool) -> Left { self.left.get_or_init(|| self.released(terminate)).await.clone() }

    async fn released(&self, terminate: bool) -> Left {
        let before = self.debuggee();
        self.shift(|held| (!held.phase.ended()).then_some(Phase::Detached));
        let (ends, stopped) = (terminate || matches!(self.started.target, Opened::Launch(_)), before.phase.stopped());
        let (cleared, places) = (Registry { placed: Vec::new(), exceptions: Some(Vec::new()) }, before.registry.places());
        for (index, program) in before.programs.iter().enumerate().rev().filter(|(_, program)| !before.phase.ended() && !program.connection.is_closed()) {
            let changes = BreakpointChanges { places: &places, functions: true, exceptions: true };
            settled("clear breakpoints", GRACE, self.apply(index, changes, Some(&cleared))).await;
            if let Some(thread_id) = stopped.filter(|stop| !ends && stop.program == index).and_then(|stop| stop.event.thread_id) {
                settled("continue", GRACE, program.connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None })).await;
            }
            let disconnect = DisconnectArguments { restart: Some(false), terminate_debuggee: Some(ends), suspend_debuggee: Some(false) };
            settled("disconnect", GRACE, program.connection.request::<requests::Disconnect>(disconnect)).await;
        }
        self.quit.cancel();
        settled("adapter exit", GRACE.saturating_mul(2), self.gone.cancelled().map(Ok)).await;
        let state = async {
            let Some(pid) = before.pid.map_or_else(|| before.adapter.map(Target::child_of).transpose().map(Option::flatten), |pid| Ok(Some(pid)))? else { return Ok(None) };
            let exited = OptionFuture::from(NonZero::new(pid).filter(|_| ends).map(|watched| time::timeout(GRACE, rasm_process::exited(watched)))).await;
            let read = match exited {
                Some(Ok(watched)) => watched.map(|()| Liveness::Gone).map_err(|source| Fault::Watch { pid, source })?,
                Some(Err(time::error::Elapsed { .. })) | None => Target::liveness(pid)?,
            };
            match (ends, read) {
                (false, Liveness::Stopped) => {
                    kill(Pid::from_raw(pid.cast_signed()), Signal::SIGCONT).map_err(|source| Fault::Signal { signal: Signal::SIGCONT, pid, source })?;
                    Target::liveness(pid).map(Some)
                }
                (true, Liveness::Stopped) | (true | false, Liveness::Running | Liveness::Gone) => Ok(Some(read)),
            }
        };
        match (state.await, before.stranded) {
            (Err(error), _) => Left::Unread(Arc::new(error)),
            (Ok(Some(Liveness::Gone)), _) => Left::Ended,
            (Ok(None), _) if ends => Left::Ended,
            (Ok(None), _) => Left::Unwatched,
            (Ok(Some(Liveness::Running | Liveness::Stopped)), Some(stranded)) => Left::Stranded(stranded),
            (Ok(Some(live @ (Liveness::Running | Liveness::Stopped))), None) => Left::Live(live),
        }
    }

    async fn connect(self: &Arc<Self>) -> Result<usize, DerangError> {
        let (connection, received) = match &self.adapter.reach {
            Reach::Address(address) => {
                self.drained.cancel();
                self.gone.cancel();
                dial(*address, &self.tracker).await?
            }
            Reach::Pipes { program, arguments } => {
                let (stdin, stdout) = self.spawned(program, arguments)?;
                Connection::open(stdout, stdin, &self.tracker)
            }
            Reach::Announced { program, arguments } => {
                let (_, stdout) = self.spawned(program, arguments)?;
                let address = self.announced(program, stdout).await?;
                dial(address, &self.tracker).await?
            }
        };
        Ok(self.listen(connection, received, self.adapter.reach.to_string()))
    }

    fn spawned(self: &Arc<Self>, program: &Utf8Path, arguments: &[String]) -> Result<(ChildStdin, ChildStdout), DerangError> {
        let mut command = Command::new(program);
        let environment = &self.adapter.environment;
        command.args(arguments).current_dir(&environment.folder).env_clear().envs(&environment.variables).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let refused = |source: io::Error| DerangError::from(Fault::Adapter { program: program.to_owned(), source });
        let mut child = rasm_process::grouped(command, GRACE).wrap(KillOnDrop).spawn().map_err(refused)?;
        let (stdin, stdout, stderr) = (child.stdin().take(), child.stdout().take(), child.stderr().take());
        self.state.send_modify(|held| held.adapter = child.id());
        let (quit, gone) = (self.quit.clone(), self.gone.clone());
        self.tracker.spawn(async move {
            let waited = match quit.run_until_cancelled(child.wait()).await {
                Some(waited) => waited,
                None => time::timeout(GRACE, child.wait()).await.unwrap_or_else(|elapsed| Err(io::Error::new(io::ErrorKind::TimedOut, elapsed))),
            };
            if let Err(error) = waited {
                tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter unreaped, killed on drop");
            }
            drop(child);
            gone.cancel();
        });
        let (owner, drained) = (Arc::clone(self), self.drained.clone());
        let lines = OptionFuture::from(stderr.map(|stderr| rasm_process::tail(stderr, 0, 65_536, move |line: &str| owner.record(Some("adapter"), false, &format!("{line}\n")))));
        self.tracker.spawn(lines.then(async move |_| drained.cancel()));
        stdin.zip(stdout).ok_or_else(|| refused(io::ErrorKind::BrokenPipe.into()))
    }

    async fn announced(&self, program: &Utf8Path, stdout: ChildStdout) -> Result<SocketAddr, DerangError> {
        let unannounced = |source: io::Error| Fault::Adapter { program: program.to_owned(), source };
        let mut printed = LinesStream::new(BufReader::new(stdout).lines());
        let parsed = |line: String| core::future::ready(line.strip_prefix("Debug server listening at ").map(str::parse::<SocketAddr>).transpose().map_err(io::Error::other));
        let found = time::timeout(HANDSHAKE, printed.by_ref().try_filter_map(parsed).try_next()).await.map_err(|elapsed| unannounced(io::Error::new(io::ErrorKind::TimedOut, elapsed)))?;
        let address = found.map_err(unannounced)?.ok_or_else(|| unannounced(io::ErrorKind::UnexpectedEof.into()))?;
        self.tracker.spawn(printed.try_for_each(|_| core::future::ready(Ok(()))).unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter output unread")));
        self.state.send_modify(|held| held.announced = Some(address));
        Ok(address)
    }

    async fn handshake(self: &Arc<Self>, index: usize, request: StartDebuggingRequestArgumentsRequest, configuration: Value) -> Result<(), DerangError> {
        let Configured { kind, name: _, connect: _ } = serde_path_to_error::deserialize(&configuration).map_err(|source| Fault::Configuration { source })?;
        let opened = self.program(index)?;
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
        self.update(index, |own| own.capabilities = own.capabilities.merge(declared));
        let program = self.program(index)?;
        let profile = self.adapter.language.profile();
        let started = match request {
            StartDebuggingRequestArgumentsRequest::Launch => program.connection.request::<requests::Launch>(LaunchRequestArguments { raw: configuration }).boxed(),
            StartDebuggingRequestArgumentsRequest::Attach => program.connection.request::<requests::Attach>(AttachRequestArguments { raw: configuration }).boxed(),
        };
        let configured = async {
            let mut states = self.state.subscribe();
            let waited = time::timeout(HANDSHAKE, states.wait_for(|held| held.programs.get(index).is_some_and(|own| own.initialized))).await;
            waited.map_err(|source| Retry::Handshake { limit: HANDSHAKE, source })?.map(drop).map_err(|watch::error::RecvError { .. }| DerangError::Died { stranded: None, source: None })?;
            let ready = self.program(index)?;
            if index > 0 || !profile.has(Feature::Delegated) {
                let registry = self.state.borrow().registry.clone();
                ready.needs(registry.placed.iter().flat_map(Placed::needs))?;
                ready.known(registry.exceptions.as_deref().unwrap_or_default())?;
                let changes = BreakpointChanges { places: &registry.places(), functions: true, exceptions: true };
                self.apply(index, changes, None).await?;
            }
            if ready.capabilities.supports_configuration_done_request.unwrap_or_default() {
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
        self.shift(|held| (matches!(held.phase, Phase::Starting) && (index > 0 || !profile.has(Feature::Delegated))).then_some(Phase::Running));
        let attached = profile.has(Feature::Native) && index == 0 && matches!(self.started.target, Opened::Attach(Attached::Pid(_)));
        if attached && self.modules(&ready).await?.iter().any(|module| ["libcoreclr", "libmonosgen"].iter().any(|library| module.name.starts_with(library))) {
            let expression = format!("{}process handle SIGUSR1 --pass true --stop false --notify false", profile.console);
            let handled = EvaluateArguments { expression, frame_id: None, line: None, column: None, source: None, context: Some(EvaluateArgumentsContext::Repl), format: None };
            ready.connection.request::<requests::Evaluate>(handled).await?;
        }
        if profile.has(Feature::Tracer) && index == 0 {
            let SystemInfo { pydevd } = ready.connection.request::<SystemInfo>(()).await?;
            self.state.send_modify(|held| held.tracer = Some(pydevd));
        }
        Ok(())
    }

    // --- [BREAKPOINTS]

    async fn apply(&self, index: usize, BreakpointChanges { places, functions, exceptions }: BreakpointChanges<'_>, replacing: Option<&Registry>) -> Result<(), DerangError> {
        if index == 0 && self.adapter.language.profile().has(Feature::Delegated) {
            return Ok(());
        }
        let program = self.program(index)?;
        let _ordered = program.edits.lock().await;
        if program.connection.is_closed() {
            return Ok(());
        }
        let registry = replacing.cloned().unwrap_or_else(|| self.state.borrow().registry.clone());
        for place in places {
            let (name, path) = match place {
                Place::File(file) => (file.file_name().map(str::to_owned), self.adapter.outward(file).await?),
                Place::Named(name) => (Some(name.clone()), name.clone()),
            };
            let source_lines = |placed: &Placed| placed.line().filter(|(at, _)| *at == place).map(|(_, line)| line);
            let breakpoints = registry.placed.iter().filter_map(|placed| {
                Some(SourceBreakpoint {
                    line: u64::from(source_lines(placed)?),
                    column: None,
                    condition: placed.condition.clone(),
                    hit_condition: placed.hit.clone(),
                    log_message: placed.log.clone(),
                    mode: None,
                })
            });
            let source = Source { name, path: Some(path), source_reference: None, presentation_hint: None, origin: None, sources: None, adapter_data: None, checksums: None };
            let asked = SetBreakpointsArguments { source, breakpoints: Some(breakpoints.collect()), lines: None, source_modified: Some(false) };
            let answers = program.connection.request::<requests::SetBreakpoints>(asked).await?.breakpoints;
            self.state.send_modify(|held| held.registry.bound(index, registry.placed.iter().filter(|placed| source_lines(placed).is_some()), answers));
        }
        if functions && program.can(Capability::FunctionBreakpoints) {
            let breakpoints = registry.placed.iter().filter_map(|placed| match &placed.anchor {
                Anchor::Function(name) => Some(FunctionBreakpoint { name: name.clone(), condition: placed.condition.clone(), hit_condition: placed.hit.clone() }),
                Anchor::Line(_, _) => None,
            });
            let answers = program.connection.request::<requests::SetFunctionBreakpoints>(SetFunctionBreakpointsArguments { breakpoints: breakpoints.collect() }).await?.breakpoints;
            self.state.send_modify(|held| held.registry.bound(index, registry.placed.iter().filter(|placed| placed.line().is_none()), answers));
        }
        if exceptions && program.capabilities.exception_breakpoint_filters.as_ref().is_some_and(|filters| !filters.is_empty()) {
            let filters = self.armed(&program, registry.exceptions.as_deref());
            program.connection.request::<requests::SetExceptionBreakpoints>(SetExceptionBreakpointsArguments { filters, filter_options: None, exception_options: None }).await?;
        }
        Ok(())
    }

    fn queue(self: &Arc<Self>, index: usize, places: Arc<[Place]>, functions: bool, exceptions: bool) {
        let owner = Arc::clone(self);
        self.tracker.spawn(async move {
            let changes = BreakpointChanges { places: &places, functions, exceptions };
            if let Some(Err(error)) = owner.quit.run_until_cancelled(owner.apply(index, changes, None)).await {
                owner.record(Some(NAME), false, &format!("program {index} breakpoint update failed: {}\n", Report::new(error)));
            }
        });
    }

    pub(crate) async fn breakpoints(self: &Arc<Self>, Edit { session: _, add, remove, functions, exceptions, clear }: Edit) -> Result<Vec<Row>, DerangError> {
        let (program, active, _) = self.current(None)?;
        let language = self.adapter.language;
        let added = add.iter().map(|spec| Placed::of(language, spec)).collect::<Result<Vec<_>, _>>()?;
        let removed = remove.into_iter().map(|location| Place::of(language, &location.file).map(|place| Anchor::Line(place, location.line))).collect::<Result<Vec<_>, _>>()?;
        let functions = functions.map(|listed| listed.into_iter().map(Placed::from).collect_vec());
        program.needs(iter::chain(&added, functions.iter().flatten()).flat_map(Placed::needs))?;
        program.known(exceptions.as_deref().unwrap_or_default())?;
        let (places, followers) = {
            let state = self.state.borrow();
            let affected = state.registry.placed.iter().filter(|placed| clear || removed.contains(&placed.anchor));
            let places: Arc<[Place]> = iter::chain(affected, &added).filter_map(|placed| placed.line().map(|(place, _)| place.clone())).unique().collect();
            let delegated = self.adapter.language.profile().has(Feature::Delegated);
            let followers = state
                .programs
                .iter()
                .enumerate()
                .filter(|(index, follower)| *index != active && (*index > 0 || !delegated) && follower.initialized && !follower.connection.is_closed())
                .map(|(index, _)| index)
                .collect_vec();
            (places, followers)
        };
        let changed = BreakpointChanges { places: &places, functions: functions.is_some(), exceptions: exceptions.is_some() };
        if !places.is_empty() || changed.functions || changed.exceptions {
            self.state.send_modify(|held| held.registry = core::mem::take(&mut held.registry).edited(clear, &removed, added, functions, exceptions));
            for index in followers {
                self.queue(index, Arc::clone(&places), changed.functions, changed.exceptions);
            }
            self.apply(active, changed, None).await?;
        }
        let registry = self.debuggee().registry;
        let armed = self.armed(&program, registry.exceptions.as_deref());
        let lists = [("exceptions", armed), ("filters", program.filters())].into_iter().filter(|(_, listed)| !listed.is_empty()).map(|(label, listed)| Row::new([label]).value(listed.join(", ")));
        let none = registry.placed.is_empty().then(|| Row::new(["breakpoints"]).value("none"));
        Ok(registry.placed.iter().map(|placed| placed.row("breakpoint")).chain(none).chain(lists).collect())
    }

    // --- [ANSWERS]

    pub(crate) async fn settle(&self, after: Option<u64>, limit: Duration, report: impl Fn(Duration, Option<String>), cancelled: &CancellationToken) -> Phase {
        let ready = |held: &Debuggee| match (&held.phase, after) {
            (Phase::Stopped(stop), Some(after)) => stop.sequence > after,
            (Phase::Stopped(_) | Phase::Exited { code: _ } | Phase::Failed(_) | Phase::Detached, _) => true,
            (Phase::Starting | Phase::Running, _) => false,
        };
        let (mut states, began) = (self.state.subscribe(), time::Instant::now());
        let reported = IntervalStream::new(time::interval(Duration::from_secs(1))).for_each(|_| {
            report(began.elapsed(), self.state.borrow().progress.clone());
            core::future::ready(())
        });
        tokio::select! {
            _ = time::timeout(limit, states.wait_for(ready)) => {},
            () = reported => {},
            () = cancelled.cancelled() => {},
        }
        self.state.borrow().phase.clone()
    }

    pub(crate) async fn snapshot(&self, key: u32) -> Vec<Row> {
        let held = self.debuggee();
        let (stop, previous) = match held.phase.stopped() {
            Some(stop) => self.stopped(key, stop, &held).await,
            None => (Vec::new(), held.seen.previous.clone()),
        };
        let exited = held.registry.placed.iter().filter(|placed| matches!(held.phase, Phase::Exited { code: _ }) && placed.line().is_some() && placed.log.is_none() && placed.stops == 0);
        let unhit = exited.map(|placed| {
            placed.row(match placed.binding().0 {
                Binding::Bound { moved: _ } => "unhit",
                Binding::Pending | Binding::Failed => "unbound",
            })
        });
        let children = held.programs.iter().enumerate().skip(1).map(|(index, program)| Row::new(["child".to_owned(), index.to_string()]).value(&program.name));
        let (output, next) = self.output(key, held.seen.output, Row::new(["output"]));
        self.state.send_modify(|state| state.seen = Seen { stop: held.stops, output: next, ended: held.phase.ended(), previous });
        iter::once(held.phase.row(key)).chain(stop).chain(unhit).chain(children).chain(output).collect()
    }

    pub(crate) fn notices(&self, key: u32) -> Vec<Row> {
        let (held, labels) = (self.debuggee(), vec!["session".to_owned(), key.to_string()]);
        let fresh = held.phase.stopped().map_or_else(|| held.phase.ended() && !held.seen.ended, |stop| stop.sequence > held.seen.stop);
        let read = || followed(Derang::read_tool_attr, &Read { session: Some(key), of: Of::Frames { .. }, .. });
        let phase = fresh.then(|| Row { head: labels.clone(), call: held.phase.stopped().and_then(|_| read()), ..held.phase.row(key) });
        let (output, next) = self.output(key, held.seen.output, Row { head: labels, ..Row::default() });
        self.state.send_modify(|state| state.seen = Seen { stop: held.stops, output: next, ended: held.phase.ended(), ..held.seen.clone() });
        phase.into_iter().chain(output).collect()
    }

    fn output(&self, key: u32, since: u64, hidden: Row) -> (Vec<Row>, u64) {
        const SHOWN_LINES: usize = 40;
        let Printed { lines, next, dropped: _ } = self.printed(since, false);
        let runs = lines.into_iter().dedup_with_count().collect_vec();
        let skipped = runs.len().saturating_sub(SHOWN_LINES);
        let read = || followed(Derang::read_tool_attr, &Read { session: Some(key), of: Of::Output { since }, .. });
        let earlier = (skipped > 0).then(|| Row { call: read(), ..hidden.value(format!("{skipped} earlier output lines")) });
        let shown = runs.into_iter().skip(skipped).map(|(times, line)| Row::new(["output"]).value(line).facts((times > 1).then(|| format!("{times} times"))).cut(0));
        (earlier.into_iter().chain(shown).collect(), next)
    }

    async fn stopped(&self, key: u32, stop: &Stop, held: &Debuggee) -> (Vec<Row>, Option<Visited>) {
        const SHOWN_LOCALS: usize = 60;
        let seen = &held.seen;
        let Some(program) = held.programs.get(stop.program) else { return (Vec::new(), seen.previous.clone()) };
        let thrown = stop.event.thread_id.filter(|_| stop.event.reason == StoppedEventReason::Exception && program.capabilities.supports_exception_info_request.unwrap_or_default());
        let read = async {
            let (frames, total) = program.frames(stop.event.thread_id, 0).await?;
            let focus = frames.iter().position(|frame| !self.external(frame)).unwrap_or_default();
            let scopes = OptionFuture::from(frames.get(focus).map(|frame| self.scopes(stop.program, program, frame.id))).await.transpose()?.unwrap_or_default();
            let reference = scopes.into_iter().find(|scope| !scope.expensive).map(|scope| scope.variables_reference).filter(|reference| *reference > 0);
            let locals = OptionFuture::from(reference.map(|reference| self.variables(stop.program, program, reference, None, None))).await.transpose()?.unwrap_or_default();
            let exception = OptionFuture::from(thrown.map(|thread_id| program.connection.request::<Thrown>(ExceptionInfoArguments { thread_id }))).await.transpose()?;
            Ok::<_, DerangError>((frames, total, focus, locals, exception))
        };
        let (frames, total, focus, locals, exception) = match read.await {
            Ok(read) => read,
            Err(error) => return (vec![Row::new(["stop"]).value("unread").facts([Report::new(error)])], seen.previous.clone()),
        };
        let unsourced = frames.first().filter(|frame| frame.source.as_ref().is_none_or(|source| source.path.is_none())).and_then(|frame| frame.module_id.as_ref());
        let loaded = unsourced.and_then(|id| held.modules.iter().find(|module| &module.id == id)).map(module);
        let visited = frames.get(focus).map(|frame| Visited { name: frame.name.clone(), path: frame.source.as_ref().and_then(|source| source.path.clone()), locals: locals.clone() });
        let repeated = seen.previous.as_ref().filter(|previous| visited.as_ref().is_some_and(|now| (&now.name, &now.path) == (&previous.name, &previous.path)));
        let changed = repeated.map(|previous| {
            let [earlier, later] = [previous.locals.as_slice(), locals.as_slice()].map(|listed| listed.iter().map(|value| (value.name.as_str(), value.value.as_str())).collect::<BTreeMap<_, _>>());
            let changed = earlier.keys().merge(later.keys()).dedup().filter_map(|name| match (earlier.get(name), later.get(name)) {
                (Some(was), Some(now)) if was == now => None,
                (was, now) => Some(Row::new(["changed", name]).value(format!("{} -> {}", was.unwrap_or(&"(none)"), now.unwrap_or(&"(gone)")))),
            });
            let changed = changed.collect_vec();
            let none = changed.is_empty().then(|| Row::new(["changed"]).value("none"));
            changed.into_iter().chain(none).collect_vec()
        });
        let values = changed.unwrap_or_else(|| locals.iter().take(SHOWN_LOCALS).map(|value| variable("local", value).cut(2)).collect());
        let scopes = || followed(Derang::read_tool_attr, &Read { session: Some(key), of: Of::Scopes { .. }, .. });
        let more = locals.len().checked_sub(SHOWN_LOCALS).filter(|more| *more > 0).map(|more| Row { call: scopes(), ..Row::new(["locals"]).value(format!("{more} more")) });
        let rows = exception.iter().flat_map(thrown_rows).chain(self.framed(key, &frames, total, 0, SHOWN_FRAMES)).chain(loaded).chain(values).chain(more).collect();
        (rows, visited)
    }

    fn framed(&self, key: u32, frames: &[StackFrame], total: Option<u64>, start: u64, shown: usize) -> Vec<Row> {
        let row = |position: usize, index: u64, frame: &StackFrame| {
            let at = frame.source.as_ref().and_then(|source| source.path.as_deref()).map(|path| format!("{}:{}", self.adapter.inward(path), frame.line));
            Row { cut: (position >= SHOWN_FRAMES).then_some(1), ..Row::new(["frame".to_owned(), index.to_string()]).value(&frame.name).facts(at) }
        };
        let runs = iter::zip(start.., frames.iter().take(shown)).enumerate().chunk_by(|(_, (_, frame))| self.external(frame));
        let rows = runs.into_iter().flat_map(|(hidden, run)| match (hidden, run.collect_vec().as_slice()) {
            (true, [(_, (first, _)), .., (_, (last, _))]) => vec![Row::new(["frames".to_owned(), format!("{first}-{last}")]).value("external, no source")],
            (true, listed @ ([] | [_])) | (false, listed) => listed.iter().map(|(position, (index, frame))| row(*position, *index, frame)).collect(),
        });
        let end = start.saturating_add(frames.len().min(shown).saturating_cast());
        let more = total.unwrap_or_else(|| start.saturating_add(frames.len().saturating_cast())).checked_sub(end).filter(|more| *more > 0);
        let later = |count: u64| Row {
            call: followed(Derang::read_tool_attr, &Read { session: Some(key), of: Of::Frames { start: Some(end), .. }, .. }),
            ..Row::new(["frames"]).value(format!("{count} more"))
        };
        rows.chain(more.map(later)).collect()
    }

    // --- [INSPECTION]

    pub(crate) async fn read(&self, key: u32, Read { session: _, target, of }: Read) -> Result<Vec<Row>, DerangError> {
        let current = self.current(target);
        match of {
            Of::Output { since } => {
                let Printed { lines, next, dropped } = self.printed(since, false);
                let dropped = dropped.then(|| Row::new(["dropped"]).value("older lines left the kept window"));
                Ok(lines.into_iter().map(|line| Row::new(["output"]).value(line)).chain([Row::new(["next"]).value(next)]).chain(dropped).collect())
            }
            Of::Frames { thread, start } => {
                let ((program, _, stopped), start) = (current?, start.unwrap_or_default());
                let (frames, total) = program.frames(thread.or(stopped), start).await?;
                Ok(self.framed(key, &frames, total, start, frames.len()))
            }
            Of::Scopes { thread, frame, scope } => {
                let (program, index, stopped) = current?;
                let frame_id = program.frames(thread.or(stopped), 0).await?.0.into_iter().nth(frame).ok_or(DerangError::Frame { frame })?.id;
                let scopes = self.scopes(index, &program, frame_id).await?;
                let chosen = scopes.iter().filter(|held| scope.as_ref().is_none_or(|name| &held.name == name)).collect_vec();
                if let (Some(name), []) = (scope.as_ref(), chosen.as_slice()) {
                    return Err(Retry::Scope { name: name.clone(), held: scopes.iter().map(|held| held.name.clone()).collect() }.into());
                }
                let read = stream::iter(chosen.into_iter().enumerate()).then(async |(position, held)| {
                    let deferred = held.expensive || held.presentation_hint == Some(ScopePresentationHint::Registers) || held.variables_reference == 0 || (scope.is_none() && position > 0);
                    let values = OptionFuture::from((!deferred).then(|| self.variables(index, &program, held.variables_reference, None, None))).await.transpose()?.unwrap_or_default();
                    let facts = iter::once(format!("ref {}", held.variables_reference)).chain(deferred.then(|| "read by its ref".to_owned()));
                    Ok::<_, DerangError>(Row::new(["scope", held.name.as_str()]).facts(facts).rows(values.iter().map(|value| variable(&held.name.to_lowercase(), value))))
                });
                Ok(iter::once(Row::new(["frame"]).value(frame)).chain(read.try_collect::<Vec<_>>().await?).collect())
            }
            Of::Value { reference, start, count } => {
                let (program, index, _) = current?;
                self.rescoped(index, &program, reference).await?;
                Ok(self.variables(index, &program, reference, start, count).await?.iter().map(|value| variable("value", value)).collect())
            }
            Of::Threads => {
                let (program, _, stopped) = current?;
                let threads = program.connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads;
                Ok(threads.into_iter().map(|held| Row::new(["thread".to_owned(), held.id.to_string()]).value(held.name).facts((Some(held.id) == stopped).then_some("stopped"))).collect())
            }
            Of::Modules { start, count } => {
                let (program, _, _) = current?;
                let listed = self.modules(&program).await?;
                Ok(listed.iter().skip(start.unwrap_or_default().saturating_cast()).take(count.map_or(usize::MAX, u64::saturating_cast)).map(module).collect())
            }
            Of::Exception { thread } => {
                let (program, _, stopped) = current?;
                let thread_id = thread.or(stopped).ok_or(DerangError::Thread)?;
                Ok(thrown_rows(&program.connection.request::<Thrown>(ExceptionInfoArguments { thread_id }).await?))
            }
        }
    }

    pub(crate) async fn evaluate(&self, Evaluate { session: _, expression, frame, target, form }: Evaluate) -> Result<Vec<Row>, DerangError> {
        let (program, index, stopped) = self.current(target)?;
        let thread = stopped.ok_or(DerangError::Running)?;
        let frame_id = program.frames(Some(thread), 0).await?.0.into_iter().nth(frame.unwrap_or_default()).map(|held| held.id);
        let (connection, mark) = (&program.connection, self.output.with_mut(|output| output.next));
        let (value, kind, reference, memory, console) = match form {
            Form::Set { value, reference: Some(reference) } => {
                program.needs([Capability::SetVariable])?;
                self.rescoped(index, &program, reference).await?;
                let set = connection.request::<requests::SetVariable>(SetVariableArguments { variables_reference: reference, name: expression, value, format: None }).await?;
                (set.value, set.type_, set.variables_reference.unwrap_or_default(), set.memory_reference, false)
            }
            Form::Set { value, reference: None } => {
                program.needs([Capability::SetExpression])?;
                let set = connection.request::<requests::SetExpression>(SetExpressionArguments { expression, value, frame_id, format: None }).await?;
                (set.value, set.type_, set.variables_reference.unwrap_or_default(), set.memory_reference, false)
            }
            Form::Evaluated { context } => {
                let (expression, asked) = match context {
                    Context::Repl => (format!("{}{expression}", self.adapter.language.profile().console), EvaluateArgumentsContext::Repl),
                    Context::Watch => (expression, EvaluateArgumentsContext::Watch),
                };
                let answer = connection.request::<requests::Evaluate>(EvaluateArguments { expression, frame_id, line: None, column: None, source: None, context: Some(asked), format: None }).await?;
                self.update(index, |own| own.origins.entry(answer.variables_reference).or_default().extend(frame_id));
                (answer.result, answer.type_, answer.variables_reference, answer.memory_reference, context == Context::Repl)
            }
        };
        let printed = self.printed(mark, !console).lines.into_iter().map(|line| Row::new(["printed"]).value(line));
        Ok(iter::once(Row::new(["result"]).value(value).facts(facts(kind.as_deref(), reference, memory.as_deref()))).chain(printed).collect())
    }

    // --- [EXECUTION]

    pub(crate) async fn resume(&self, action: &Action, thread: Option<i64>, target: Option<usize>) -> Result<Option<(u64, Option<TemporaryBreakpoint>)>, DerangError> {
        let after = self.stops();
        let idle = self.state.borrow().phase.stopped().is_none();
        let until = match (action, idle) {
            (Action::Wait, _) => return Ok(Some((after, None))),
            (Action::Continue | Action::Next | Action::StepIn | Action::StepOut | Action::Until(_), true) => return Ok(None),
            (Action::Until(location), false) => Some((Place::of(self.adapter.language, &location.file)?, location.line)),
            (Action::Continue | Action::Next | Action::StepIn | Action::StepOut, false) | (Action::Pause, _) => None,
        };
        let (program, index, stopped) = self.current(target)?;
        if *action == Action::Pause && stopped.is_some() {
            return Ok(None);
        }
        let (thread_id, connection) = (program.thread(thread.or(stopped)).await?, &program.connection);
        let mut temporary = None;
        if let Some((place, line)) = until {
            self.state.send_if_modified(|held| {
                temporary = held.registry.temporary(index, place, line);
                temporary.is_some()
            });
        }
        let advanced = async {
            if let Some(TemporaryBreakpoint { program: _, place, line: _, previous: _ }) = &temporary {
                self.apply(index, BreakpointChanges { places: slice::from_ref(place), .. }, None).await?;
            }
            match action {
                Action::Wait => Ok(false),
                Action::Continue | Action::Until(_) => connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None }).await.map(|_| true),
                Action::Next => connection.request::<requests::Next>(NextArguments { thread_id, single_thread: None, granularity: None }).await.map(|()| true),
                Action::StepIn => connection.request::<requests::StepIn>(StepInArguments { thread_id, single_thread: None, target_id: None, granularity: None }).await.map(|()| true),
                Action::StepOut => connection.request::<requests::StepOut>(StepOutArguments { thread_id, single_thread: None, granularity: None }).await.map(|()| true),
                Action::Pause => connection.request::<requests::Pause>(PauseArguments { thread_id }).await.map(|()| false),
            }
        }
        .await;
        let resumed = match advanced {
            Ok(resumed) => resumed,
            Err(error) => {
                if let Some(temporary) = temporary {
                    self.forget(temporary).await?;
                }
                return Err(error);
            }
        };
        self.shift(|held| held.phase.stopped().is_some_and(|stop| resumed && stop.sequence <= after).then_some(Phase::Running));
        Ok(Some((after, temporary)))
    }

    pub(crate) async fn forget(&self, TemporaryBreakpoint { program, place, line, previous }: TemporaryBreakpoint) -> Result<(), DerangError> {
        self.state.send_modify(|held| {
            held.registry.placed.retain(|placed| placed.line() != Some((&place, line)));
            held.registry.placed.extend(previous);
        });
        if self.state.borrow().phase.ended() {
            return Ok(());
        }
        self.apply(program, BreakpointChanges { places: &[place], .. }, None).await
    }

    pub(crate) async fn in_program(&self) -> Result<bool, DerangError> {
        let held = self.debuggee();
        let internal = self.adapter.language.profile().has(Feature::Internal);
        let stopped = held.phase.stopped().filter(|_| internal).and_then(|stop| held.programs.get(stop.program).map(|program| (program, stop.event.thread_id)));
        match stopped {
            Some((program, thread)) => Ok(program.frames(thread, 0).await?.0.first().is_some_and(|top| top.source.as_ref().is_some_and(|source| source.path.is_some()))),
            None => Ok(true),
        }
    }

    // --- [PROGRAMS]

    fn current(&self, target: Option<usize>) -> Result<(Program, usize, Option<i64>), DerangError> {
        let held = self.state.borrow();
        let stop = match &held.phase {
            Phase::Failed(cause) => return Err(DerangError::Failed { source: Arc::clone(cause) }),
            Phase::Exited { code } => return Err(DerangError::Exited { code: *code }),
            Phase::Detached => return Err(DerangError::Detached),
            Phase::Stopped(stop) => Some(stop),
            Phase::Starting | Phase::Running => None,
        };
        let index = target.or_else(|| stop.map(|stop| stop.program)).or_else(|| held.programs.iter().rposition(|program| !program.connection.is_closed())).unwrap_or_default();
        let program = held.programs.get(index).cloned().ok_or(Fault::Program { index })?;
        Ok((program, index, stop.filter(|stop| stop.program == index).and_then(|stop| stop.event.thread_id)))
    }

    async fn scopes(&self, index: usize, program: &Program, frame_id: u64) -> Result<Vec<Scope>, DerangError> {
        let scopes = program.connection.request::<requests::Scopes>(ScopesArguments { frame_id }).await?.scopes;
        self.update(index, |own| scopes.iter().for_each(|scope| own.origins.entry(scope.variables_reference).or_default().extend([frame_id])));
        Ok(scopes)
    }

    async fn variables(&self, index: usize, program: &Program, reference: u64, start: Option<u64>, count: Option<u64>) -> Result<Vec<Variable>, DerangError> {
        let listed = program.connection.request::<requests::Variables>(VariablesArguments { variables_reference: reference, filter: None, start, count, format: None }).await?.variables;
        self.update(index, |own| {
            let frames = own.origins.get(&reference).cloned().unwrap_or_default();
            listed.iter().filter(|value| value.variables_reference > 0).for_each(|value| own.origins.entry(value.variables_reference).or_default().extend(&frames));
        });
        Ok(listed)
    }

    async fn rescoped(&self, index: usize, program: &Program, reference: u64) -> Result<(), DerangError> {
        let frames = program.origins.get(&reference).cloned().unwrap_or_default();
        let frame_id = match &frames.iter().copied().collect_vec() {
            [only] => *only,
            [] => return Err(DerangError::Expired { reference }),
            [_, _, ..] => return Err(Retry::Shared { reference, frames: frames.len() }.into()),
        };
        self.scopes(index, program, frame_id).await.map(drop)
    }
}

impl Session {
    pub(crate) async fn open(started: Start<Opened>, caller: &Utf8Path, registry: Registry, tracker: &TaskTracker) -> Result<Self, DerangError> {
        let ((adapter, configuration), request) = match &started.target {
            Opened::Launch(launch) => (Adapter::launched(&started, launch, caller, &registry.places()).await?, StartDebuggingRequestArgumentsRequest::Launch),
            Opened::Attach(attached) => (Adapter::attached(&started, attached, caller).await?, StartDebuggingRequestArgumentsRequest::Attach),
        };
        let pid = match &started.target {
            Opened::Attach(Attached::Pid(pid)) => Some(*pid),
            Opened::Launch(_) | Opened::Attach(Attached::Address(_) | Attached::Websocket(_) | Attached::Specifier(_)) => None,
        };
        let core = Arc::new(Core {
            started,
            adapter,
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
        let connected = async {
            core.handshake(core.connect().await?, request, configuration).await?;
            let mut states = core.state.subscribe();
            let running = time::timeout(HANDSHAKE, states.wait_for(|held| !matches!(held.phase, Phase::Starting))).await;
            running.map_err(|source| Retry::Handshake { limit: HANDSHAKE, source })?.map(drop).map_err(|watch::error::RecvError { .. }| DerangError::Died { stranded: None, source: None })
        };
        let failed = connected.await.map_err(Arc::new).err().or_else(|| match &core.state.borrow().phase {
            Phase::Failed(cause) => Some(Arc::clone(cause)),
            Phase::Starting | Phase::Running | Phase::Stopped(_) | Phase::Exited { code: _ } | Phase::Detached => None,
        });
        let Some(cause) = failed else { return Ok(session) };
        core.quit.cancel();
        settled("drain adapter output", GRACE, core.drained.cancelled().map(Ok)).await;
        core.shift(|held| (!held.phase.ended()).then(|| Phase::Failed(Arc::clone(&cause))));
        Err(Fault::Unstarted { cause, output: core.printed(0, false).lines }.into())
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

fn variable(label: &str, value: &Variable) -> Row {
    Row::new([label, value.name.as_str()]).value(&value.value).facts(facts(value.type_.as_deref(), value.variables_reference, value.memory_reference.as_deref()))
}

fn facts(kind: Option<&str>, reference: u64, memory: Option<&str>) -> impl Iterator<Item = String> {
    let kind = kind.filter(|kind| !kind.is_empty()).map(|kind| format!("type {kind}"));
    iter::chain(kind, (reference > 0).then(|| format!("ref {reference}"))).chain(memory.map(|memory| format!("memory {memory}")))
}

fn module(module: &Module) -> Row {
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

async fn dial(address: SocketAddr, tracker: &TaskTracker) -> Result<(Connection, BoxStream<'static, Received>), DerangError> {
    let (reader, writer) = TcpStream::connect(address).await.map_err(|source| Fault::Connect { address, source })?.into_split();
    Ok(Connection::open(reader, writer, tracker))
}
