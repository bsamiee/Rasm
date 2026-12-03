use core::net::{Ipv4Addr, SocketAddr};
use core::num::NonZero;
use core::pin::pin;
use core::time::Duration;
use core::{fmt, future, iter, mem};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::error::Report;
use std::io;
use std::process::Stdio;
use std::sync::{Arc, OnceLock};

use breakpoints::{Changes, Registry};
use camino::{Utf8Path, Utf8PathBuf};
use dap_types::messages::{Events, Request as Asked};
use dap_types::requests::{self, Request as _};
use dap_types::{
    AttachRequestArguments, Capabilities, ConfigurationDoneArguments, ContinueArguments, DisconnectArguments, EvaluateArguments, EvaluateArgumentsContext, InitializeRequestArguments,
    InitializeRequestArgumentsPathFormat, InvalidatedAreas, LaunchRequestArguments, Module, ModuleEventReason, OutputEventCategory, Source, StackFrame, StackTraceArguments,
    StartDebuggingRequestArguments, StartDebuggingRequestArgumentsRequest, StoppedEvent, StoppedEventReason, TerminateArguments, ThreadEventReason, ThreadsArgument,
};
use futures::future::{BoxFuture, OptionFuture, Shared};
use futures::stream::BoxStream;
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, TryStreamExt as _};
use itertools::Itertools as _;
#[cfg(unix)]
use nix::sys::signal::{Signal, kill};
#[cfg(unix)]
use nix::unistd::Pid;
use nonempty_collections::{NEVec, NonEmptyIterator as _};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::Row;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use stops::Visited;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::net::{TcpStream, lookup_host};
use tokio::process::{ChildStdin, ChildStdout, Command};
use tokio::sync::{Mutex, OnceCell, watch};
use tokio::time;
use tokio_stream::wrappers::LinesStream;
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::TaskTracker;

use crate::adapter::{Adapter, Feature, GRACE, Invocation, Language, Liveness, Reach, Target};
use crate::dap::{Connection, Received};
use crate::tools::{Attached, Catch, Opened, SessionId, Start};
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
    ExceptionInfo,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub(crate) enum Stranded {
    #[display("left suspended at its stop")]
    Held,
    #[display("may be left suspended")]
    Unsure,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Stage {
    Connected,
    Initialized,
    Configured,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, derive_more::Display)]
#[display(rename_all = "lowercase")]
enum Cause {
    Pause,
    Entry,
    Breakpoint,
    Until,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME: &str = env!("CARGO_PKG_NAME");
const HANDSHAKE: Duration = Duration::from_secs(60);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub(crate) enum Phase {
    Starting,
    Running,
    #[display("stopped")]
    Stopped(Stop),
    #[display("exited")]
    Exited {
        code: Option<u64>,
    },
    #[display("failed")]
    Failed(Arc<DerangError>),
    Detached,
}

#[derive(Debug, Clone)]
pub(crate) struct Stop {
    halts: NEVec<Halt>,
}

#[derive(Debug, Clone)]
struct Halt {
    event: StoppedEvent,
    program: usize,
    cause: Option<Cause>,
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

#[derive(Debug)]
pub(crate) struct State {
    pub(crate) phase: Phase = Phase::Starting,
    pub(crate) registry: Registry,
    pub(crate) system: Option<SystemInfo> = None,
    stops: u64 = 0,
    asked: Option<Cause>,
    debuggees: Vec<Debuggee> = Vec::new(),
    progress: Option<String> = None,
    exit: Option<u64> = None,
    announced: Option<SocketAddr> = None,
    stranded: Option<Stranded> = None,
    output: Output = Output { .. },
    seen: Seen = Seen { .. },
}

#[derive(Debug)]
struct Seen {
    stop: u64 = 0,
    output: u64 = 0,
    ended: bool = false,
    children: Vec<bool> = Vec::new(),
    previous: Option<Visited> = None,
}

#[derive(Debug, Clone)]
struct Debuggee {
    name: String,
    connection: Connection,
    capabilities: Capabilities,
    stage: Stage = Stage::Connected,
    pid: Option<u32> = None,
    threads: BTreeSet<i64> = BTreeSet::new(),
    origins: BTreeMap<u64, BTreeSet<u64>> = BTreeMap::new(),
    modules: Vec<Module> = Vec::new(),
    edits: Arc<Mutex<()>>,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Origin {
    program: Option<usize> = None,
    label: Option<String> = None,
    location: Option<String> = None,
    quiet: bool = false,
}

#[derive(Debug, derive_more::Display)]
#[display("{}{text}", fmt::from_fn(|formatter| origin.label.as_ref().map_or(Ok(()), |label| write!(formatter, "[{label}] "))))]
struct Line {
    index: u64,
    origin: Origin,
    text: String,
}

#[derive(Debug)]
struct Output {
    lines: VecDeque<Line> = VecDeque::new(),
    next: u64 = 0,
    partial: BTreeMap<Origin, String> = BTreeMap::new(),
}

#[derive(Debug)]
struct Spawned {
    exited: Shared<BoxFuture<'static, ()>>,
    drained: Shared<BoxFuture<'static, ()>>,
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
    const fn ended(&self) -> bool {
        match self {
            Self::Starting | Self::Running | Self::Stopped(_) => false,
            Self::Exited { code: _ } | Self::Failed(_) | Self::Detached => true,
        }
    }

    const fn stop(&self) -> Option<&Stop> {
        match self {
            Self::Stopped(stop) => Some(stop),
            Self::Starting | Self::Running | Self::Exited { code: _ } | Self::Failed(_) | Self::Detached => None,
        }
    }
}

impl Stop {
    fn sequence(&self) -> u64 { self.halts.nonempty_iter().map(|halt| halt.sequence).max() }

    fn focus(&self, program: Option<usize>) -> Option<&Halt> {
        let rank = |halt: &&Halt| (halt.cause >= Some(Cause::Breakpoint), halt.cause.is_none() && halt.event.reason == StoppedEventReason::Exception, halt.cause.is_some(), halt.sequence);
        self.halts.iter().filter(|halt| program.is_none_or(|index| halt.program == index)).max_by_key(rank)
    }

    fn resumed(&self, resumed: impl Fn(&Halt) -> bool) -> Option<Phase> {
        self.halts.iter().any(&resumed).then(|| self.halts.clone().retain(|halt| !resumed(halt)).map_or(Phase::Running, |halts| Phase::Stopped(Self { halts })))
    }
}

impl Debuggee {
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
            Capability::ExceptionInfo => held.supports_exception_info_request,
        };
        declared.unwrap_or_default()
    }

    fn needs(&self, wanted: impl IntoIterator<Item = Capability>) -> Result<(), DerangError> {
        wanted.into_iter().find(|capability| !self.can(*capability)).map_or(Ok(()), |capability| Err(Retry::Undeclared { capability }.into()))
    }

    fn known(&self, stated: &[Catch]) -> Result<(), DerangError> {
        let declared = self.capabilities.exception_breakpoint_filters.iter().flatten().map(|held| held.filter.clone()).collect_vec();
        let unknown = stated.iter().map(|held| &held.filter).filter(|filter| !declared.contains(filter)).cloned().collect_vec();
        if !unknown.is_empty() {
            return Err(Retry::Filters { unknown, declared }.into());
        }
        self.needs(stated.iter().any(|held| held.condition.is_some()).then_some(Capability::ExceptionConditions))
    }

    fn thread(&self, thread: Option<i64>) -> Result<i64, DerangError> { thread.or_else(|| self.threads.first().copied()).ok_or(DerangError::Thread) }

    async fn frames(&self, thread: Option<i64>, start: u64, count: Option<u64>) -> Result<(Vec<StackFrame>, Option<u64>), DerangError> {
        const FRAMES: u64 = 20;
        let asked = StackTraceArguments { thread_id: self.thread(thread)?, start_frame: Some(start), levels: Some(count.unwrap_or(FRAMES)), format: None };
        let answer = self.connection.request::<requests::StackTrace>(asked).await?;
        Ok((answer.stack_frames, answer.total_frames))
    }

    async fn frame(&self, thread: Option<i64>, frame: usize) -> Result<StackFrame, DerangError> {
        self.frames(thread, frame.saturating_cast(), Some(1)).await?.0.into_iter().next().ok_or(DerangError::Frame { frame })
    }
}

impl Line {
    fn row(&self, carrier: usize) -> Row {
        let program = self.origin.program.filter(|program| *program > carrier).map(|program| format!("program {program}"));
        Row::new(["output"]).value(self).facts(iter::chain(self.origin.location.clone(), program))
    }
}

impl Output {
    fn append(&mut self, origin: &Origin, text: &str) {
        const KEPT: usize = 4000;
        self.lines.extend(iter::zip(self.next.., text.lines()).map(|(index, line)| Line { index, origin: origin.clone(), text: line.to_owned() }));
        self.next = self.lines.back().map_or(self.next, |last| last.index.saturating_add(1));
        self.lines.retain_back(KEPT);
    }

    fn flush(&mut self) {
        for (origin, rest) in mem::take(&mut self.partial) {
            self.append(&origin, &rest);
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Core {
    pub(crate) id: SessionId,
    pub(crate) start: Start<Opened>,
    adapter: Adapter,
    state: watch::Sender<State>,
    left: OnceCell<Left>,
    spawned: OnceLock<Spawned>,
    quit: CancellationToken,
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

    pub(crate) fn read<T>(&self, reader: impl FnOnce(&State) -> T) -> T { reader(&self.state.borrow()) }

    fn carrier(&self) -> usize { usize::from(self.adapter.language.profile().has(Feature::Delegated)) }

    fn debuggee(&self, index: usize) -> Result<Debuggee, DerangError> { self.read(|held| held.debuggees.get(index).cloned()).ok_or_else(|| Fault::Program { index }.into()) }

    fn update(&self, index: usize, change: impl FnOnce(&mut Debuggee)) { self.state.send_modify(|held| held.debuggees.get_mut(index).map_or((), change)) }

    fn shift(&self, next: impl FnOnce(&State) -> Option<Phase>) -> bool { self.state.send_if_modified(|held| next(held).map(|phase| held.phase = phase).is_some()) }

    pub(crate) fn listener(&self) -> Option<SocketAddr> {
        let injected = self.adapter.language == Language::Python && matches!(self.start.target, Opened::Attach(Attached::Pid(_)));
        match &self.adapter.reach {
            Reach::Address(address) if injected => Some(*address),
            Reach::Address(_) | Reach::Pipes(_) | Reach::Announced { invocation: _, announcement: _, temporary: _ } => None,
        }
    }

    fn record(&self, origin: &Origin, text: &str) {
        let stripped = anstream::adapter::strip_str(text).to_string();
        self.state.send_modify(|held| {
            let output = &mut held.output;
            let mut buffered = iter::chain(output.partial.remove(origin), [stripped]).collect::<String>();
            let rest = buffered.split_off(buffered.rfind('\n').map_or(0, |at| at.saturating_add(1)));
            output.partial.extend((!rest.is_empty()).then(|| (origin.clone(), rest)));
            output.append(origin, &buffered);
        });
    }

    fn note(&self, line: impl fmt::Display) { self.record(&Origin { label: Some(NAME.to_owned()), .. }, &format!("{line}\n")); }

    // --- [EVENTS]

    fn noticed(self: &Arc<Self>, index: usize, event: Events) {
        match event {
            Events::Initialized(declared) => self.update(index, |own| {
                own.stage = own.stage.max(Stage::Initialized);
                own.capabilities = own.capabilities.merge(declared.unwrap_or_default());
            }),
            Events::Capabilities(changed) => self.update(index, |own| own.capabilities = own.capabilities.merge(changed.capabilities)),
            Events::Stopped(event) => self.state.send_modify(|held| {
                let asked = held.asked.take();
                let cause = held.registry.hit(index, event.hit_breakpoint_ids.as_deref().unwrap_or_default()).or(asked);
                if let Some(own) = held.debuggees.get_mut(index) {
                    own.origins.clear();
                    own.threads.extend(event.thread_id);
                }
                held.stops = held.stops.saturating_add(1);
                let others = held.phase.stop().into_iter().flat_map(|stop| stop.halts.iter()).filter(|other| (other.program, other.event.thread_id) != (index, event.thread_id)).cloned().collect_vec();
                let mut halts = NEVec::new(Halt { event, program: index, cause, sequence: held.stops });
                halts.extend(others);
                if !held.phase.ended() {
                    held.phase = Phase::Stopped(Stop { halts });
                }
            }),
            Events::Continued(continued) => {
                let resumed = |halt: &Halt| halt.program == index && (continued.all_threads_continued.unwrap_or(true) || halt.event.thread_id == Some(continued.thread_id));
                self.shift(|held| held.phase.stop().and_then(|stop| stop.resumed(resumed)));
            }
            Events::Thread(changed) => self.update(index, |own| match changed.reason {
                ThreadEventReason::Started => drop(own.threads.insert(changed.thread_id)),
                ThreadEventReason::Exited => drop(own.threads.remove(&changed.thread_id)),
                _ => {}
            }),
            Events::Exited(exited) if index == self.carrier() => self.state.send_modify(|held| held.exit = Some(exited.exit_code)),
            Events::Terminated(_)
                if index == 0
                    && self.shift(|held| {
                        (!held.phase.ended()).then_some(match (&self.start.target, held.exit) {
                            (Opened::Attach(_), None) => Phase::Detached,
                            (Opened::Launch(_) | Opened::Attach(_), code) => Phase::Exited { code },
                        })
                    }) =>
                self.retire(),
            Events::Output(output) => {
                let label = match &output.category {
                    Some(OutputEventCategory::Telemetry) => return,
                    Some(OutputEventCategory::Stdout) => None,
                    Some(named) => spelled(named),
                    None => spelled(&OutputEventCategory::Console),
                };
                let console = matches!(output.category, None | Some(OutputEventCategory::Console));
                let quiet = console && self.read(|held| held.debuggees.get(index).is_some_and(|own| own.stage < Stage::Configured));
                let location = output.source.as_ref().and_then(|source| source.path.as_deref()).zip(output.line).map(|(path, line)| format!("{path}:{line}"));
                self.record(&Origin { program: Some(index), label, location, quiet }, &output.output);
            }
            Events::Breakpoint(changed) => self.state.send_modify(|held| held.registry.changed(index, &changed)),
            Events::Module(changed) => self.update(index, |own| {
                own.modules.retain(|module| module.id != changed.module.id);
                own.modules.extend((changed.reason != ModuleEventReason::Removed).then_some(changed.module));
            }),
            Events::Process(process) => match process.system_process_id.map(u32::try_from).transpose() {
                Ok(pid) => self.update(index, |own| own.pid = own.pid.or(pid)),
                Err(error) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter process id out of range"),
            },
            Events::Invalidated(invalidated) => {
                let stale = invalidated.areas.as_deref().is_none_or(|areas| areas.iter().any(|area| matches!(area, InvalidatedAreas::All | InvalidatedAreas::Variables | InvalidatedAreas::Stacks)));
                if stale {
                    self.update(index, |own| own.origins.clear());
                }
            }
            Events::ProgressStart(started) =>
                self.state.send_modify(|held| held.progress = Some(started.message.map_or_else(|| started.title.clone(), |message| format!("{}: {message}", started.title)))),
            Events::ProgressUpdate(updated) => self.state.send_modify(|held| held.progress = updated.message.or_else(|| held.progress.take())),
            Events::ProgressEnd(_) => self.state.send_modify(|held| held.progress = None),
            Events::Exited(_) | Events::Terminated(_) | Events::LoadedSource(_) | Events::Memory(_) | Events::Other(_) => {}
        }
    }

    fn asked(self: &Arc<Self>, index: usize, asked: &Asked) {
        let started = asked.arguments.clone().filter(|_| asked.command == requests::StartDebugging::COMMAND).map(serde_path_to_error::deserialize::<_, StartDebuggingRequestArguments>);
        let refusal = match &started {
            Some(Ok(_)) => None,
            Some(Err(undecoded)) => Some(format!("undecodable: {}", Report::new(undecoded))),
            None => Some(format!("{NAME} answers no {}", asked.command)),
        };
        if let Err(error) = self.debuggee(index).and_then(|debuggee| debuggee.connection.respond(asked, refusal)) {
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
                let address = stated.or_else(|| owner.read(|held| held.announced)).ok_or(Fault::Unaddressed)?;
                let (connection, received) = dial(address, &owner.tracker).await?;
                let index = owner.listen(connection, received, name.unwrap_or_else(|| "child".to_owned()));
                owner.handshake(index, request, configuration).await
            };
            let Err(error) = opened.await else { return };
            let failed = Arc::new(error);
            if !owner.shift(|held| matches!(held.phase, Phase::Starting).then(|| Phase::Failed(Arc::clone(&failed)))) {
                owner.note(format_args!("child failed: {}", Report::new(&failed)));
            }
        });
    }

    fn listen(self: &Arc<Self>, connection: Connection, received: BoxStream<'static, Received>, name: String) -> usize {
        let mut index = 0;
        self.state.send_modify(|held| {
            index = held.debuggees.len();
            held.debuggees.push(Debuggee { name, connection, capabilities: Capabilities::default(), edits: Arc::default(), .. });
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
                    let stranded = attached.then_some(held.phase.stop().map_or(Stranded::Unsure, |_| Stranded::Held));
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
        let ends = terminate || matches!(self.start.target, Opened::Launch(_));
        let (stop, debuggees, places, stranded, exited) =
            self.read(|held| (held.phase.stop().cloned(), held.debuggees.clone(), held.registry.places(), held.stranded, matches!(held.phase, Phase::Exited { code: _ })));
        let live = self.shift(|held| (!held.phase.ended()).then_some(Phase::Detached));
        let pid = match &self.start.target {
            Opened::Attach(Attached::Pid(pid)) => Some(*pid),
            Opened::Launch(_) | Opened::Attach(Attached::Address(_) | Attached::Websocket(_) | Attached::Specifier(_) | Attached::Wait(_) | Attached::Core { core: _, program: _ }) =>
                debuggees.get(self.carrier()).and_then(|debuggee| debuggee.pid),
        };
        let (cleared, changes) = (Registry::cleared(), Changes { places: places.into(), functions: true, data: true, exceptions: true });
        for (index, debuggee) in debuggees.iter().enumerate().rev().filter(|(_, debuggee)| !debuggee.connection.is_closed()) {
            if live {
                bounded("clear breakpoints", GRACE, breakpoints::apply(self, index, changes.clone(), Some(&cleared))).await;
            }
            if let Some(thread_id) = stop.as_ref().and_then(|stop| stop.focus(Some(index))).and_then(|halt| halt.event.thread_id).filter(|_| live && !ends) {
                bounded("continue", GRACE, debuggee.connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None })).await;
            }
            if let Some(expression) = self.adapter.release.filter(|_| live && index == 0 && !ends) {
                let closed =
                    EvaluateArguments { expression: expression.to_owned(), frame_id: None, line: None, column: None, source: None, context: Some(EvaluateArgumentsContext::Repl), format: None };
                bounded("release", GRACE, debuggee.connection.request::<requests::Evaluate>(closed)).await;
            }
            if live && ends && debuggee.capabilities.supports_terminate_request.unwrap_or_default() {
                bounded("terminate", GRACE, debuggee.connection.request::<requests::Terminate>(TerminateArguments { restart: None })).await;
            }
            let disconnect = DisconnectArguments { restart: Some(false), terminate_debuggee: Some(ends), suspend_debuggee: Some(false) };
            bounded("disconnect", GRACE, debuggee.connection.request::<requests::Disconnect>(disconnect)).await;
            debuggee.connection.close();
        }
        self.quit.cancel();
        let adapter = OptionFuture::from(self.spawned.get().map(|spawned| spawned.exited.clone()));
        bounded("adapter exit", GRACE.saturating_mul(2), adapter.map(Ok)).await;
        let state = async {
            let Some(pid) = pid else { return Ok(None) };
            let watched = OptionFuture::from(NonZero::new(pid).filter(|_| ends).map(|watched| time::timeout(GRACE, rasm_process::exited(watched)))).await;
            let read = match watched {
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
        match (state.await, stranded) {
            (Err(error), _) => Left::Unread(Arc::new(error)),
            (Ok(Some(Liveness::Gone)), _) => Left::Ended,
            (Ok(None), _) if ends || exited => Left::Ended,
            (Ok(None), _) => Left::Unwatched,
            (Ok(Some(Liveness::Running | Liveness::Stopped)), Some(stranded)) => Left::Stranded(stranded),
            (Ok(Some(liveness @ (Liveness::Running | Liveness::Stopped))), None) => Left::Live(liveness),
        }
    }

    async fn connect(self: &Arc<Self>) -> Result<usize, DerangError> {
        let (connection, received) = match &self.adapter.reach {
            Reach::Address(address) => dial(*address, &self.tracker).await?,
            Reach::Pipes(invocation) => {
                let (stdin, stdout) = self.spawn(invocation)?;
                Connection::open(stdout, stdin, &self.tracker)
            }
            Reach::Announced { invocation, announcement, temporary: _ } => {
                let (_, stdout) = self.spawn(invocation)?;
                let address = self.announced(invocation, announcement, stdout).await?;
                dial(address, &self.tracker).await?
            }
        };
        Ok(self.listen(connection, received, self.adapter.reach.to_string()))
    }

    fn spawn(self: &Arc<Self>, Invocation { program, arguments }: &Invocation) -> Result<(ChildStdin, ChildStdout), DerangError> {
        let mut command = Command::new(program);
        let environment = &self.adapter.environment;
        command.args(arguments).current_dir(&environment.folder).env_clear().envs(&environment.variables).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let refused = |source: io::Error| DerangError::from(Fault::Adapter { program: program.clone(), source });
        let mut child = rasm_process::grouped(command, GRACE).spawn().map_err(refused)?;
        let (stdin, stdout, stderr) = (child.stdin().take(), child.stdout().take(), child.stderr().take());
        let quit = self.quit.clone();
        let exited = self.tracker.spawn(async move {
            let waited = match quit.run_until_cancelled(child.wait()).await {
                Some(waited) => waited,
                None => time::timeout(GRACE, child.wait()).await.unwrap_or_else(|elapsed| Err(io::Error::new(io::ErrorKind::TimedOut, elapsed))),
            };
            if let Err(error) = waited {
                tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter unreaped, killed on drop");
            }
            drop(child);
        });
        let (owner, adapter) = (Arc::clone(self), Origin { label: Some("adapter".to_owned()), quiet: true, .. });
        let lines = OptionFuture::from(stderr.map(|stderr| rasm_process::tail(stderr, 0, 65_536, move |line: &str| owner.record(&adapter, &format!("{line}\n")))));
        let drained = self.tracker.spawn(lines);
        self.spawned.get_or_init(|| Spawned { exited: exited.map(drop).boxed().shared(), drained: drained.map(drop).boxed().shared() });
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
        let died = |watch::error::RecvError { .. }| DerangError::Died { stranded: None, source: None };
        let Configured { kind, name: _, connect: _ } = serde_path_to_error::deserialize(&configuration).map_err(|source| Fault::Configuration { source })?;
        let opened = self.debuggee(index)?;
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
            supports_memory_references: Some(false),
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
        let delegated = index < self.carrier();
        let started = match request {
            StartDebuggingRequestArgumentsRequest::Launch => opened.connection.request::<requests::Launch>(LaunchRequestArguments { raw: configuration }).boxed(),
            StartDebuggingRequestArgumentsRequest::Attach => opened.connection.request::<requests::Attach>(AttachRequestArguments { raw: configuration }).boxed(),
        };
        let mut states = self.state.subscribe();
        let initialized = states.wait_for(|held| held.phase.ended() || held.debuggees.get(index).is_some_and(|own| own.stage >= Stage::Initialized));
        let (mut started, mut initialized) = (pin!(started), pin!(initialized));
        let answered = tokio::select! {
            answered = &mut started => answered.map(|()| true)?,
            waited = &mut initialized => waited.map(|_| false).map_err(died)?,
        };
        if answered {
            time::timeout(HANDSHAKE, &mut initialized).await.map_err(|source| Retry::Handshake { limit: HANDSHAKE, source })?.map(drop).map_err(died)?;
        }
        if self.read(|held| held.phase.ended()) {
            return Ok(());
        }
        let ready = self.debuggee(index)?;
        if !delegated {
            let (wanted, exceptions, places) = self.read(|held| (held.registry.capabilities().collect_vec(), held.registry.exceptions.clone(), held.registry.places()));
            ready.needs(wanted)?;
            ready.known(exceptions.as_deref().unwrap_or_default())?;
            breakpoints::apply(self, index, Changes { places: places.into(), functions: true, data: true, exceptions: true }, None).await?;
        }
        if ready.capabilities.supports_configuration_done_request.unwrap_or_default() {
            ready.connection.request::<requests::ConfigurationDone>(ConfigurationDoneArguments {}).await?;
        }
        self.update(index, |own| own.stage = Stage::Configured);
        if !answered {
            started.await?;
        }
        self.shift(|held| (matches!(held.phase, Phase::Starting) && !delegated).then_some(Phase::Running));
        if !delegated {
            let listed = ready.connection.request::<requests::Threads>(ThreadsArgument {}).await.map(|answer| answer.threads);
            let threads = match listed {
                Err(DerangError::Fault(Fault::Refused { command: _, message: _, detail: _ })) => Vec::new(),
                answer => answer?,
            };
            self.update(index, |own| own.threads.extend(threads.iter().map(|thread| thread.id)));
        }
        if index == 0 && self.adapter.language.profile().has(Feature::Tracer) {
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
        let (rows, asked) = (mem::take(&mut adapter.rows), start.stop_on_entry.then_some(Cause::Entry));
        let core = Arc::new(Core {
            id,
            start,
            adapter,
            state: watch::Sender::new(State { registry, asked, .. }),
            left: OnceCell::new(),
            spawned: OnceLock::new(),
            quit: CancellationToken::new(),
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
        let failed = connected.await.map_err(Arc::new).err().or_else(|| {
            core.read(|held| match &held.phase {
                Phase::Failed(cause) => Some(Arc::clone(cause)),
                Phase::Starting | Phase::Running | Phase::Stopped(_) | Phase::Exited { code: _ } | Phase::Detached => None,
            })
        });
        let Some(cause) = failed else { return Ok((session, rows)) };
        core.shift(|held| (!held.phase.ended()).then(|| Phase::Failed(Arc::clone(&cause))));
        let left = core.release(false).await;
        let drained = OptionFuture::from(core.spawned.get().map(|spawned| spawned.drained.clone()));
        bounded("drain adapter output", GRACE, drained.map(Ok)).await;
        core.state.send_modify(|held| held.output.flush());
        let output = core.read(|held| held.output.lines.iter().map(ToString::to_string).collect());
        Err(Fault::Unstarted { cause, output, left }.into())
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

async fn bounded<T>(step: &'static str, limit: Duration, work: impl Future<Output = Result<T, DerangError>>) {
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
