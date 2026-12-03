use core::net::{Ipv4Addr, SocketAddr};
use core::num::NonZero;
use core::pin::pin;
use core::time::Duration;
use core::{future, iter, mem};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::error::Report;
use std::io;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use breakpoints::{Changes, Registry};
use camino::{Utf8Path, Utf8PathBuf};
use dap_types::messages::{Events, Request as Asked};
use dap_types::requests::{self, Request as _};
use dap_types::{
    AttachRequestArguments, Capabilities, ConfigurationDoneArguments, ContinueArguments, DisconnectArguments, EvaluateArguments, EvaluateArgumentsContext, InitializeRequestArguments,
    InitializeRequestArgumentsPathFormat, InvalidatedAreas, LaunchRequestArguments, Module, ModuleEventReason, ModulesArguments, OutputEventCategory, Source, StackFrame, StackTraceArguments,
    StartDebuggingRequestArguments, StartDebuggingRequestArgumentsRequest, StoppedEvent, StoppedEventReason, ThreadEventReason, ThreadsArgument, Variable,
};
use futures::future::OptionFuture;
use futures::stream::BoxStream;
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, TryStreamExt as _};
use itertools::Itertools as _;
#[cfg(unix)]
use nix::sys::signal::{Signal, kill};
#[cfg(unix)]
use nix::unistd::Pid;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::{Call, Row};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::net::{TcpStream, lookup_host};
use tokio::process::{ChildStdin, ChildStdout, Command};
use tokio::sync::{Mutex as AsyncMutex, OnceCell, watch};
use tokio::time;
use tokio_stream::wrappers::LinesStream;
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::TaskTracker;

use crate::adapter::{Adapter, Feature, GRACE, Invocation, Language, Liveness, Reach, Target};
use crate::dap::{Connection, Received};
use crate::tools::{Action, Attached, Catch, Derang, Opened, Resume, SessionId, Start};
use crate::{DerangError, Fault, Retry};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "kebab-case")]
pub(crate) enum Capability {
    Conditions,
    HitCounts,
    Logpoints,
    FunctionBreakpoints,
    DataBreakpoints,
    ExceptionConditions,
    SetVariable,
    SetExpression,
    StepInTargets,
    GotoTargets,
    RestartFrame,
    LoadedSources,
    ClipboardContext,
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

#[derive(Debug, Clone)]
pub(crate) struct State {
    pub(crate) phase: Phase = Phase::Starting,
    pub(crate) registry: Registry,
    pub(crate) system: Option<SystemInfo> = None,
    stops: u64 = 0,
    programs: Vec<Program> = Vec::new(),
    progress: Option<String> = None,
    pid: Option<u32>,
    exit: Option<u64> = None,
    modules: Vec<Module> = Vec::new(),
    announced: Option<SocketAddr> = None,
    stranded: Option<Stranded> = None,
    seen: Seen = Seen { .. },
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

#[derive(Debug, Clone)]
struct Program {
    name: String,
    connection: Connection,
    capabilities: Capabilities,
    initialized: bool = false,
    threads: BTreeSet<i64> = BTreeSet::new(),
    origins: BTreeMap<u64, BTreeSet<u64>> = BTreeMap::new(),
    edits: Arc<AsyncMutex<()>>,
}

#[derive(Debug)]
struct Printed {
    lines: Vec<String>,
    next: u64,
    dropped: bool,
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
pub(crate) struct SystemInfo {
    pub(crate) python: Interpreter,
    pub(crate) process: Process,
    pub(crate) pydevd: Pydevd,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct Interpreter {
    pub(crate) version: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct Process {
    pub(crate) executable: String,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Pydevd {
    pub(crate) using_cython: bool,
}

impl requests::Request for SystemInfo {
    type Arguments = ();
    type Response = Self;

    const COMMAND: &'static str = "pydevdSystemInfo";
}

impl Place {
    fn of(language: Language, given: &str) -> Result<Self, DerangError> {
        match (given.starts_with('<') && given.ends_with('>'), language.profile().has(Feature::Named)) {
            (true, true) => Ok(Self::Named(given.to_owned())),
            (true, false) => Err(Retry::Source { name: given.to_owned(), language }.into()),
            (false, _) => Ok(Self::File(given.into())),
        }
    }

    fn source(&self) -> Source {
        let (name, path) = match self {
            Self::File(file) => (file.file_name().map(str::to_owned), file.to_string()),
            Self::Named(name) => (Some(name.clone()), name.clone()),
        };
        Source { name, path: Some(path), source_reference: None, presentation_hint: None, origin: None, sources: None, adapter_data: None, checksums: None }
    }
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

    pub(crate) fn row(&self, session: SessionId) -> Row {
        let state = Row::new(["state"]);
        let waited = || Call::new(Derang::resume_tool_attr, &Resume { action: Action::Wait, session, .. });
        match self {
            Self::Starting => state.value("starting").call(waited()),
            Self::Running => state.value("running").call(waited()),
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
            Capability::DataBreakpoints => held.supports_data_breakpoints,
            Capability::ExceptionConditions => held.supports_exception_filter_options,
            Capability::SetVariable => held.supports_set_variable,
            Capability::SetExpression => held.supports_set_expression,
            Capability::StepInTargets => held.supports_step_in_targets_request,
            Capability::GotoTargets => held.supports_goto_targets_request,
            Capability::RestartFrame => held.supports_restart_frame,
            Capability::LoadedSources => held.supports_loaded_sources_request,
            Capability::ClipboardContext => held.supports_clipboard_context,
        };
        declared.unwrap_or_default()
    }

    fn needs(&self, wanted: impl IntoIterator<Item = Capability>) -> Result<(), DerangError> {
        wanted.into_iter().find(|capability| !self.can(*capability)).map_or(Ok(()), |capability| Err(Retry::Undeclared { capability }.into()))
    }

    fn filters(&self) -> Vec<String> { self.capabilities.exception_breakpoint_filters.iter().flatten().map(|declared| declared.filter.clone()).collect() }

    fn known(&self, stated: &[Catch]) -> Result<(), DerangError> {
        let declared = self.filters();
        let unknown = stated.iter().map(|held| &held.filter).filter(|filter| !declared.contains(filter)).cloned().collect_vec();
        if !unknown.is_empty() {
            return Err(Retry::Filters { unknown, declared }.into());
        }
        self.needs(stated.iter().any(|held| held.condition.is_some()).then_some(Capability::ExceptionConditions))
    }

    async fn thread(&self, thread: Option<i64>) -> Result<i64, DerangError> {
        match thread.or_else(|| self.threads.first().copied()) {
            Some(thread) => Ok(thread),
            None => self.connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads.first().map(|first| first.id).ok_or(DerangError::Thread),
        }
    }

    async fn frames(&self, thread: Option<i64>, start: u64, count: Option<u64>) -> Result<(Vec<StackFrame>, Option<u64>), DerangError> {
        const FRAMES: u64 = 20;
        let thread_id = self.thread(thread).await?;
        let asked = StackTraceArguments { thread_id, start_frame: Some(start), levels: Some(count.unwrap_or(FRAMES)), format: None };
        let answer = self.connection.request::<requests::StackTrace>(asked).await?;
        Ok((answer.stack_frames, answer.total_frames))
    }

    async fn frame(&self, thread: Option<i64>, frame: usize) -> Result<StackFrame, DerangError> {
        self.frames(thread, frame.saturating_cast(), Some(1)).await?.0.into_iter().next().ok_or(DerangError::Frame { frame })
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Core {
    pub(crate) id: SessionId,
    pub(crate) start: Start<Opened>,
    adapter: Adapter,
    state: watch::Sender<State>,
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

    pub(crate) fn state(&self) -> State { self.state.borrow().clone() }

    fn stops(&self) -> u64 { self.state.borrow().stops }

    fn program(&self, index: usize) -> Result<Program, DerangError> { self.state.borrow().programs.get(index).cloned().ok_or_else(|| Fault::Program { index }.into()) }

    fn update(&self, index: usize, change: impl FnOnce(&mut Program)) { self.state.send_modify(|held| held.programs.get_mut(index).map_or((), change)) }

    fn shift(&self, next: impl FnOnce(&State) -> Option<Phase>) -> bool { self.state.send_if_modified(|held| next(held).map(|phase| held.phase = phase).is_some()) }

    pub(crate) fn listener(&self) -> Option<SocketAddr> {
        let injected = self.adapter.language == Language::Python && matches!(self.start.target, Opened::Attach(Attached::Pid(_)));
        match &self.adapter.reach {
            Reach::Address(address) if injected => Some(*address),
            Reach::Address(_) | Reach::Pipes(_) | Reach::Announced { invocation: _, announcement: _ } => None,
        }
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
                held.registry.stopped(index, hit);
                if let Some(program) = held.programs.get_mut(index) {
                    program.origins.clear();
                    program.threads.extend(event.thread_id);
                }
                held.stops = held.stops.saturating_add(1);
                held.phase = Phase::Stopped(Stop { event, program: index, sequence: held.stops });
            }),
            Events::Continued(continued) => {
                let resumed = |stop: &Stop| stop.program == index && (continued.all_threads_continued == Some(true) || stop.event.thread_id == Some(continued.thread_id));
                self.shift(|held| held.phase.stopped().is_some_and(resumed).then_some(Phase::Running));
            }
            Events::Thread(changed) => self.update(index, |program| match changed.reason {
                ThreadEventReason::Started => drop(program.threads.insert(changed.thread_id)),
                ThreadEventReason::Exited => drop(program.threads.remove(&changed.thread_id)),
                _ => {}
            }),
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
            Events::Breakpoint(changed) => self.state.send_modify(|held| held.registry.changed(index, &changed)),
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
            Events::Exited(_) | Events::Terminated(_) | Events::Process(_) | Events::LoadedSource(_) | Events::Memory(_) | Events::Other(_) => {}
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
                    Some(Connect { host, port }) => lookup_host((host.unwrap_or_else(|| Ipv4Addr::LOCALHOST.to_string()), port)).await.map_err(|source| Fault::Lookup { port, source })?.next(),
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
            future::ready(())
        }));
        index
    }

    fn received(self: &Arc<Self>, index: usize, item: Received) {
        match item {
            Received::Event(event) => self.noticed(index, *event),
            Received::Asked(asked) => self.asked(index, &asked),
            Received::Closed(_) if index > 0 => tracing::debug!(index, "child adapter connection closed"),
            Received::Closed(source) => {
                let attached = matches!(self.start.target, Opened::Attach(_));
                let died = self.state.send_if_modified(|held| {
                    let stranded = attached.then_some(held.phase.stopped().map_or(Stranded::Unsure, |_| Stranded::Held));
                    let failed = (!held.phase.ended()).then(|| Phase::Failed(Arc::new(DerangError::Died { stranded, source })));
                    failed.map(|phase| (held.stranded, held.phase) = (stranded, phase)).is_some()
                });
                if died {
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
        let before = self.state();
        self.shift(|held| (!held.phase.ended()).then_some(Phase::Detached));
        let (ends, stopped) = (terminate || matches!(self.start.target, Opened::Launch(_)), before.phase.stopped());
        let cleared = Registry::cleared();
        let changes = Changes { places: before.registry.places().into(), functions: true, data: true, exceptions: true };
        for (index, program) in before.programs.iter().enumerate().rev().filter(|(_, program)| !before.phase.ended() && !program.connection.is_closed()) {
            settled("clear breakpoints", GRACE, breakpoints::apply(self, index, changes.clone(), Some(&cleared))).await;
            if let Some(thread_id) = stopped.filter(|stop| !ends && stop.program == index).and_then(|stop| stop.event.thread_id) {
                settled("continue", GRACE, program.connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None })).await;
            }
            if let Some(expression) = self.adapter.release.filter(|_| index == 0 && !ends) {
                let closed =
                    EvaluateArguments { expression: expression.to_owned(), frame_id: None, line: None, column: None, source: None, context: Some(EvaluateArgumentsContext::Repl), format: None };
                settled("release", GRACE, program.connection.request::<requests::Evaluate>(closed)).await;
            }
            let disconnect = DisconnectArguments { restart: Some(false), terminate_debuggee: Some(ends), suspend_debuggee: Some(false) };
            settled("disconnect", GRACE, program.connection.request::<requests::Disconnect>(disconnect)).await;
            program.connection.close();
        }
        self.quit.cancel();
        settled("adapter exit", GRACE.saturating_mul(2), self.gone.cancelled().map(Ok)).await;
        let state = async {
            let Some(pid) = before.pid else { return Ok(None) };
            let exited = OptionFuture::from(NonZero::new(pid).filter(|_| ends).map(|watched| time::timeout(GRACE, rasm_process::exited(watched)))).await;
            let read = match exited {
                Some(Ok(watched)) => watched.map(|()| Liveness::Gone).map_err(|source| Fault::Watch { pid, source })?,
                Some(Err(time::error::Elapsed { .. })) | None => Target::liveness(pid).await?,
            };
            match (ends, read) {
                #[cfg(unix)]
                (false, Liveness::Stopped) => {
                    kill(Pid::from_raw(pid.cast_signed()), Signal::SIGCONT).map_err(|source| Fault::Signal { signal: Signal::SIGCONT, pid, source })?;
                    Target::liveness(pid).await.map(Some)
                }
                (_, Liveness::Stopped | Liveness::Running | Liveness::Gone) => Ok(Some(read)),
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
            Reach::Pipes(invocation) => {
                let (stdin, stdout) = self.spawned(invocation)?;
                Connection::open(stdout, stdin, &self.tracker)
            }
            Reach::Announced { invocation, announcement } => {
                let (_, stdout) = self.spawned(invocation)?;
                let address = self.announced(invocation, announcement, stdout).await?;
                dial(address, &self.tracker).await?
            }
        };
        Ok(self.listen(connection, received, self.adapter.reach.to_string()))
    }

    fn spawned(self: &Arc<Self>, Invocation { program, arguments }: &Invocation) -> Result<(ChildStdin, ChildStdout), DerangError> {
        let mut command = Command::new(program);
        let environment = &self.adapter.environment;
        command.args(arguments).current_dir(&environment.folder).env_clear().envs(&environment.variables).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let refused = |source: io::Error| DerangError::from(Fault::Adapter { program: program.clone(), source });
        let mut child = rasm_process::grouped(command, GRACE).spawn().map_err(refused)?;
        let (stdin, stdout, stderr) = (child.stdin().take(), child.stdout().take(), child.stderr().take());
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

    async fn announced(&self, invocation: &Invocation, announcement: &str, stdout: ChildStdout) -> Result<SocketAddr, DerangError> {
        let unannounced = |source: io::Error| Fault::Adapter { program: invocation.program.clone(), source };
        let mut printed = LinesStream::new(BufReader::new(stdout).lines());
        let parsed = |line: String| future::ready(line.strip_prefix(announcement).map(str::parse::<SocketAddr>).transpose().map_err(io::Error::other));
        let found = time::timeout(HANDSHAKE, printed.by_ref().try_filter_map(parsed).try_next()).await.map_err(|elapsed| unannounced(io::Error::new(io::ErrorKind::TimedOut, elapsed)))?;
        let address = found.map_err(unannounced)?.ok_or_else(|| unannounced(io::ErrorKind::UnexpectedEof.into()))?;
        self.tracker.spawn(printed.try_for_each(|_| future::ready(Ok(()))).unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter output unread")));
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
        let delegated = index == 0 && profile.has(Feature::Delegated);
        let started = match request {
            StartDebuggingRequestArgumentsRequest::Launch => program.connection.request::<requests::Launch>(LaunchRequestArguments { raw: configuration }).boxed(),
            StartDebuggingRequestArgumentsRequest::Attach => program.connection.request::<requests::Attach>(AttachRequestArguments { raw: configuration }).boxed(),
        };
        let configured = async {
            let mut states = self.state.subscribe();
            let waited = time::timeout(HANDSHAKE, states.wait_for(|held| held.programs.get(index).is_some_and(|own| own.initialized))).await;
            waited.map_err(|source| Retry::Handshake { limit: HANDSHAKE, source })?.map(drop).map_err(|watch::error::RecvError { .. }| DerangError::Died { stranded: None, source: None })?;
            let ready = self.program(index)?;
            if !delegated {
                let registry = self.state.borrow().registry.clone();
                ready.needs(registry.capabilities())?;
                ready.known(registry.exceptions.as_deref().unwrap_or_default())?;
                breakpoints::apply(self, index, Changes { places: registry.places().into(), functions: true, data: true, exceptions: true }, None).await?;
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
        self.shift(|held| (matches!(held.phase, Phase::Starting) && !delegated).then_some(Phase::Running));
        if profile.has(Feature::Tracer) && index == 0 {
            let system = ready.connection.request::<SystemInfo>(()).await?;
            self.state.send_modify(|held| held.system = Some(system));
        }
        Ok(())
    }
}

impl Session {
    pub(crate) async fn open(id: SessionId, start: Start<Opened>, caller: &Utf8Path, registry: Registry, tracker: &TaskTracker) -> Result<(Self, Vec<Row>), DerangError> {
        let ((mut adapter, configuration), request) = match &start.target {
            Opened::Launch(launch) => (Adapter::launched(&start, launch, caller, &registry.places()).await?, StartDebuggingRequestArgumentsRequest::Launch),
            Opened::Attach(attached) => (Adapter::attached(&start, attached, caller).await?, StartDebuggingRequestArgumentsRequest::Attach),
        };
        let rows = mem::take(&mut adapter.rows);
        let pid = match &start.target {
            Opened::Attach(Attached::Pid(pid)) => Some(*pid),
            Opened::Launch(_) | Opened::Attach(Attached::Address(_) | Attached::Websocket(_) | Attached::Specifier(_) | Attached::Wait(_) | Attached::Core { core: _, program: _ }) => None,
        };
        let core = Arc::new(Core {
            id,
            start,
            adapter,
            state: watch::Sender::new(State { registry, pid, .. }),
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
        let Some(cause) = failed else { return Ok((session, rows)) };
        core.shift(|held| (!held.phase.ended()).then(|| Phase::Failed(Arc::clone(&cause))));
        let left = core.release(false).await;
        settled("drain adapter output", GRACE, core.drained.cancelled().map(Ok)).await;
        Err(Fault::Unstarted { cause, output: core.printed(0, false).lines, left }.into())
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

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) mod breakpoints;
pub(crate) mod inspection;
pub(crate) mod stops;
