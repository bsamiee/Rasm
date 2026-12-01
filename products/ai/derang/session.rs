use core::net::SocketAddr;
use core::num::NonZero;
use core::pin::pin;
use core::time::Duration;
use core::{iter, slice};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::error::Report;
use std::io;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use camino::Utf8Path;
use dap_types::messages::{Events, OtherEvent, Request as Asked};
use dap_types::requests::{self, Request as _};
use dap_types::{
    AttachRequestArguments, Breakpoint, Capabilities, ConfigurationDoneArguments, ContinueArguments, DisconnectArguments, EvaluateArguments, EvaluateArgumentsContext, ExceptionInfoArguments,
    FunctionBreakpoint, InitializeRequestArguments, InitializeRequestArgumentsPathFormat, InvalidatedAreas, LaunchRequestArguments, Module, ModuleEventReason, ModuleId, ModulesArguments,
    NextArguments, OutputEventCategory, PauseArguments, Scope, ScopePresentationHint, ScopesArguments, SetBreakpointsArguments, SetExceptionBreakpointsArguments, SetExpressionArguments,
    SetFunctionBreakpointsArguments, SetVariableArguments, Source, SourceBreakpoint, SourcePresentationHint, StackFrame, StackFramePresentationHint, StackTraceArguments,
    StartDebuggingRequestArguments, StartDebuggingRequestArgumentsRequest, StepInArguments, StepOutArguments, StoppedEvent, StoppedEventReason, Thread, ThreadsArgument, Variable, VariablesArguments,
};
use futures::stream::BoxStream;
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, TryStreamExt as _, future, stream};
use itertools::Itertools as _;
use nix::sys::signal::{Signal, kill};
use nix::unistd::Pid;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use process_wrap::tokio::KillOnDrop;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::net::{TcpStream, lookup_host};
use tokio::process::{ChildStdin, ChildStdout, Command};
use tokio::sync::{OnceCell, watch};
use tokio::time;
use tokio_stream::wrappers::LinesStream;
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::TaskTracker;

use crate::adapter::{Adapter, Feature, GRACE, Implied, LOOPBACK, Liveness, Reach, Request, Target};
use crate::breakpoints::{Anchor, Place, Placed, Registry};
use crate::dap::{Connection, Received};
use crate::tools::{Action, Context, Edit, Evaluate, Form};
use crate::{DerangError, Fault, Part, Retry};

// --- [TYPES] ---------------------------------------------------------------------------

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

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub(crate) enum Tracer {
    #[display("compiled")]
    Compiled,
    #[display("pure python")]
    Pure,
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
    pub(crate) event: StoppedEvent,
    pub(crate) program: usize,
    pub(crate) sequence: u64,
}

#[derive(Debug, Clone, derive_more::Display)]
pub(crate) enum Left {
    #[display("ended")]
    Ended,
    #[display("{_0}")]
    Live(Liveness),
    #[display("left running")]
    Unwatched,
    #[display("{_0} by the adapter's death")]
    Stranded(Stranded),
    #[display("unread, {}", Report::new(_0))]
    Unread(Arc<DerangError>),
}

#[derive(Debug, Clone)]
pub(crate) struct Frame {
    pub(crate) index: u64,
    pub(crate) id: u64,
    pub(crate) module: Option<ModuleId>,
    pub(crate) name: String,
    pub(crate) path: Option<String>,
    pub(crate) line: u64,
    pub(crate) external: bool,
}

#[derive(Debug, Clone)]
pub(crate) struct Stopped {
    pub(crate) frames: Vec<Frame>,
    pub(crate) total: Option<u64>,
    pub(crate) focus: Option<Frame>,
    pub(crate) locals: Vec<Variable>,
    pub(crate) exception: Option<Thrown>,
    pub(crate) loaded: Option<Module>,
}

#[derive(Debug, Clone)]
pub(crate) struct Scoped {
    pub(crate) scope: Scope,
    pub(crate) values: Option<Vec<Variable>>,
}

#[derive(Debug, Clone)]
pub(crate) struct Valued {
    pub(crate) value: String,
    pub(crate) kind: Option<String>,
    pub(crate) reference: u64,
    pub(crate) memory: Option<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct Printed {
    pub(crate) lines: Vec<String>,
    pub(crate) next: u64,
    pub(crate) dropped: bool,
}

#[derive(Debug, Clone)]
pub(crate) struct Debuggee {
    pub(crate) phase: Phase = Phase::Starting,
    pub(crate) registry: Registry,
    pub(crate) tracer: Option<Tracer> = None,
    pub(crate) stops: u64 = 0,
    pub(crate) programs: Vec<Program> = Vec::new(),
    pub(crate) progress: Option<String> = None,
    pid: Option<u32>,
    exit: Option<u64> = None,
    modules: Vec<Module> = Vec::new(),
    announced: Option<SocketAddr> = None,
    adapter: Option<u32> = None,
    stranded: Option<Stranded> = None,
}

#[derive(Debug, Clone)]
pub(crate) struct Program {
    pub(crate) name: String,
    connection: Connection,
    capabilities: Capabilities,
    initialized: bool,
    origins: BTreeMap<u64, BTreeSet<u64>>,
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
pub(crate) struct Thrown {
    pub(crate) exception_id: String,
    pub(crate) description: Option<String>,
    pub(crate) details: Option<Details>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Details {
    pub(crate) message: Option<String>,
    pub(crate) type_name: Option<String>,
    pub(crate) stack_trace: Option<String>,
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

    pub(crate) const fn stopped(&self) -> Option<&Stop> {
        match self {
            Self::Stopped(stop) => Some(stop),
            Self::Starting | Self::Running | Self::Exited { code: _ } | Self::Failed(_) | Self::Detached => None,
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
            Capability::Modules => held.supports_modules_request,
            Capability::SetVariable => held.supports_set_variable,
            Capability::SetExpression => held.supports_set_expression,
            Capability::ExceptionInfo => held.supports_exception_info_request,
            Capability::ConfigurationDone => held.supports_configuration_done_request,
        };
        declared.unwrap_or_default()
    }

    fn needs(&self, wanted: impl IntoIterator<Item = Capability>) -> Result<(), DerangError> {
        wanted.into_iter().find(|capability| !self.can(*capability)).map_or(Ok(()), |capability| Err(Retry::Undeclared { capability }.into()))
    }

    pub(crate) fn filters(&self) -> Vec<String> { self.capabilities.exception_breakpoint_filters.iter().flatten().map(|declared| declared.filter.clone()).collect() }

    fn known(&self, stated: &[String]) -> Result<(), DerangError> {
        let declared = self.filters();
        let unknown = stated.iter().filter(|filter| !declared.contains(filter)).cloned().collect_vec();
        unknown.is_empty().then_some(()).ok_or_else(|| Retry::Filters { unknown, declared }.into())
    }

    async fn thread(&self, thread: Option<i64>) -> Result<i64, DerangError> {
        match thread {
            Some(thread) => Ok(thread),
            None => self.connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads.first().map(|first| first.id).ok_or(DerangError::Absent { part: Part::Thread }),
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
        let implied = self.adapter.language.implied(self.request);
        let declared = program.capabilities.exception_breakpoint_filters.iter().flatten().filter(|_| implied != Implied::Nothing);
        let armed = declared.filter(|filter| filter.default.unwrap_or_default() || matches!(implied, Implied::Also(named) if named == filter.filter));
        stated.map_or_else(|| armed.map(|filter| filter.filter.clone()).collect(), <[String]>::to_vec)
    }

    fn program(&self, index: usize) -> Result<Program, DerangError> { self.state.borrow().programs.get(index).cloned().ok_or_else(|| Fault::Program { index }.into()) }

    fn update(&self, index: usize, change: impl FnOnce(&mut Program)) { self.state.send_modify(|held| held.programs.get_mut(index).map_or((), change)) }

    fn shift(&self, next: impl FnOnce(&Debuggee) -> Option<Phase>) -> bool { self.state.send_if_modified(|held| next(held).map(|phase| held.phase = phase).is_some()) }

    fn framed(&self, start: u64, frames: Vec<StackFrame>) -> Vec<Frame> {
        let external = |frame: &StackFrame| {
            let hinted = frame.presentation_hint.is_some_and(|hint| matches!(hint, StackFramePresentationHint::Subtle | StackFramePresentationHint::Label));
            let readable =
                |source: &Source| source.source_reference.is_some_and(|reference| reference > 0) || source.path.as_deref().is_some_and(|path| Utf8Path::new(&self.adapter.inward(path)).is_file());
            hinted || frame.source.as_ref().is_none_or(|source| source.presentation_hint == Some(SourcePresentationHint::Deemphasize) || !readable(source))
        };
        let listed = iter::zip(start.., frames).map(|(index, frame)| {
            let path = frame.source.as_ref().and_then(|source| source.path.as_deref()).map(|path| self.adapter.inward(path));
            let hidden = external(&frame);
            Frame { index, id: frame.id, module: frame.module_id, name: frame.name, path, line: frame.line, external: hidden }
        });
        listed.collect()
    }

    async fn modules(&self, program: &Program) -> Result<Vec<Module>, DerangError> {
        if program.can(Capability::Modules) {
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
            output.lines.drain(..output.lines.len().saturating_sub(KEPT)).for_each(drop);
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
                let hit = event.hit_breakpoint_ids.iter().flatten().filter_map(|id| u64::try_from(*id).ok()).collect::<BTreeSet<_>>();
                held.registry.placed = held.registry.placed.drain(..).map(|placed| if hit.iter().any(|id| placed.ids.contains(id)) { placed.stopped() } else { placed }).collect();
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
                let Configured { kind: _, name, connect } = serde_path_to_error::deserialize(&configuration).map_err(|source| Fault::Configuration { source })?;
                let stated = match connect {
                    Some(Connect { host, port }) => lookup_host((host.unwrap_or_else(|| LOOPBACK.to_owned()), port)).await.map_err(|source| Fault::Lookup { port, source })?.next(),
                    None => None,
                };
                let address = stated.or_else(|| owner.state.borrow().announced).ok_or(Fault::Unaddressed)?;
                let request = match request {
                    StartDebuggingRequestArgumentsRequest::Launch => Request::Launch { test: false },
                    StartDebuggingRequestArgumentsRequest::Attach => Request::Attach { pid: None },
                };
                let (connection, received) = dial(address, &owner.tracker).await?;
                let index = owner.listen(connection, received, name.unwrap_or_else(|| "child".to_owned()));
                owner.handshake(index, request, configuration).await
            };
            if let Err(error) = opened.await {
                owner.record(Some(NAME), false, &format!("child failed: {}\n", Report::new(&error)));
            }
        });
    }

    fn listen(self: &Arc<Self>, connection: Connection, received: BoxStream<'static, Received>, name: String) -> usize {
        let mut index = 0;
        self.state.send_modify(|held| {
            index = held.programs.len();
            held.programs.push(Program { name, connection, capabilities: Capabilities::default(), initialized: false, origins: BTreeMap::new() });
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
                let (attached, stopped) = (matches!(self.request, Request::Attach { pid: _ }), self.state.borrow().phase.stopped().is_some());
                let stranded = attached.then_some(if stopped { Stranded::Held } else { Stranded::Unsure });
                self.state.send_modify(|held| held.stranded = stranded);
                if self.shift(|held| (!held.phase.ended()).then(|| Phase::Failed(Arc::new(DerangError::Died { stranded, source })))) {
                    self.retire();
                }
            }
        }
    }

    fn retire(self: &Arc<Self>) {
        let owner = Arc::clone(self);
        self.tracker.spawn(async move { owner.release(false).await });
    }

    async fn release(&self, terminate: bool) -> Left { self.left.get_or_init(|| self.released(terminate)).await.clone() }

    async fn released(&self, terminate: bool) -> Left {
        let before = self.state.borrow().clone();
        self.shift(|held| (!held.phase.ended()).then_some(Phase::Detached));
        let (ends, stopped) = (terminate || matches!(self.request, Request::Launch { test: _ }), before.phase.stopped().and_then(|stop| stop.event.thread_id));
        let (cleared, places) = (Registry { placed: Vec::new(), exceptions: Some(Vec::new()) }, before.registry.places());
        for program in before.programs.iter().rev().filter(|_| !before.phase.ended()) {
            settled("clear breakpoints", GRACE, self.apply(slice::from_ref(program), &cleared, &places)).await;
            if let Some(thread_id) = stopped.filter(|_| !ends) {
                settled("continue", GRACE, program.connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None })).await;
            }
            let disconnect = DisconnectArguments { restart: Some(false), terminate_debuggee: Some(ends), suspend_debuggee: Some(false) };
            settled("disconnect", GRACE, program.connection.request::<requests::Disconnect>(disconnect)).await;
        }
        self.quit.cancel();
        settled("adapter exit", GRACE.saturating_mul(2), self.gone.cancelled().map(Ok)).await;
        let state = async {
            let Some(pid) = before.pid.map_or_else(|| before.adapter.map(Target::child_of).transpose().map(Option::flatten), |pid| Ok(Some(pid)))? else { return Ok(None) };
            let watched = NonZero::new(pid).filter(|_| ends).map(|watched| rasm_process::exited(watched, GRACE).map_err(|source| Fault::Watch { pid, source }));
            let read = match future::OptionFuture::from(watched).await.transpose()? {
                Some(true) => Liveness::Gone,
                Some(false) | None => Target::liveness(pid)?,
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

    async fn apply(&self, programs: &[Program], registry: &Registry, places: &[Place]) -> Result<(), DerangError> {
        let sources = stream::iter(places).then(async |place| match place {
            Place::File(file) => Ok::<_, DerangError>((place, file.file_name().map(str::to_owned), self.adapter.outward(file).await?)),
            Place::Named(name) => Ok((place, Some(name.clone()), name.clone())),
        });
        let sources = sources.try_collect::<Vec<_>>().await?;
        let lined = stream::iter(programs.iter().cartesian_product(&sources)).then(async |(program, (place, name, path))| {
            let breakpoints = registry.placed.iter().filter_map(|placed| {
                let (_, line) = placed.line().filter(|(at, _)| at == place)?;
                Some(SourceBreakpoint { line: u64::from(line), column: None, condition: placed.condition.clone(), hit_condition: placed.hit.clone(), log_message: placed.log.clone(), mode: None })
            });
            let source = Source { name: name.clone(), path: Some(path.clone()), source_reference: None, presentation_hint: None, origin: None, sources: None, adapter_data: None, checksums: None };
            let asked = SetBreakpointsArguments { source, breakpoints: Some(breakpoints.collect()), lines: None, source_modified: Some(false) };
            Ok::<_, DerangError>((*place, program.connection.request::<requests::SetBreakpoints>(asked).await?.breakpoints))
        });
        lined
            .try_for_each(async |(place, bound)| {
                self.bound(bound, |held| held.line().is_some_and(|(at, _)| at == place));
                Ok(())
            })
            .await?;
        let functional = stream::iter(programs.iter().filter(|program| program.can(Capability::FunctionBreakpoints))).then(async |program| {
            let functions = registry.placed.iter().filter_map(|placed| match &placed.anchor {
                Anchor::Function(name) => Some(FunctionBreakpoint { name: name.clone(), condition: placed.condition.clone(), hit_condition: placed.hit.clone() }),
                Anchor::Line(_, _) => None,
            });
            program.connection.request::<requests::SetFunctionBreakpoints>(SetFunctionBreakpointsArguments { breakpoints: functions.collect() }).await.map(|answer| answer.breakpoints)
        });
        let unverified = |answers: Vec<Breakpoint>| answers.into_iter().map(|answer| Breakpoint { verified: false, ..answer }).collect();
        functional
            .try_for_each(async |answers| {
                self.bound(unverified(answers), |held| held.line().is_none());
                Ok(())
            })
            .await?;
        let filtered = stream::iter(programs.iter().filter(|program| !program.filters().is_empty())).then(async |program| {
            let filters = self.armed(program, registry.exceptions.as_deref());
            program.connection.request::<requests::SetExceptionBreakpoints>(SetExceptionBreakpointsArguments { filters, filter_options: None, exception_options: None }).await.map(drop)
        });
        filtered.try_collect().await
    }

    fn bound(&self, answers: Vec<Breakpoint>, holds: impl Fn(&Placed) -> bool) {
        self.state.send_modify(|held| iter::zip(held.registry.placed.iter_mut().filter(|placed| holds(placed)), answers).for_each(|(placed, answer)| placed.bind(answer)));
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
        let lines = future::OptionFuture::from(stderr.map(|stderr| rasm_process::tail(stderr, 0, 65_536, move |line: &str| owner.record(Some("adapter"), false, &format!("{line}\n")))));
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

    async fn handshake(self: &Arc<Self>, index: usize, request: Request, configuration: Value) -> Result<(), DerangError> {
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
        let (program, registry) = (self.program(index)?, self.state.borrow().registry.clone());
        program.needs(registry.placed.iter().flat_map(Placed::needs))?;
        let started = match request {
            Request::Launch { test: _ } => program.connection.request::<requests::Launch>(LaunchRequestArguments { raw: configuration }).boxed(),
            Request::Attach { pid: _ } => program.connection.request::<requests::Attach>(AttachRequestArguments { raw: configuration }).boxed(),
        };
        let configured = async {
            let mut states = self.state.subscribe();
            let waited = time::timeout(HANDSHAKE, states.wait_for(|held| held.programs.get(index).is_some_and(|own| own.initialized))).await;
            waited.map_err(|source| Retry::Handshake { limit: HANDSHAKE, source })?.map(drop).map_err(|watch::error::RecvError { .. }| DerangError::Died { stranded: None, source: None })?;
            let ready = self.program(index)?;
            ready.known(registry.exceptions.as_deref().unwrap_or_default())?;
            self.apply(slice::from_ref(&ready), &registry, &registry.places()).await?;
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
        self.shift(|held| matches!(held.phase, Phase::Starting).then_some(Phase::Running));
        let profile = self.adapter.language.profile();
        let attached = profile.has(Feature::Native) && matches!(request, Request::Attach { pid: Some(_) });
        if attached && self.modules(&ready).await?.iter().any(|module| ["libcoreclr", "libmonosgen"].iter().any(|library| module.name.starts_with(library))) {
            let expression = format!("{}process handle SIGUSR1 --pass true --stop false --notify false", profile.console);
            let handled = EvaluateArguments { expression, frame_id: None, line: None, column: None, source: None, context: Some(EvaluateArgumentsContext::Repl), format: None };
            ready.connection.request::<requests::Evaluate>(handled).await?;
        }
        if profile.has(Feature::Tracer) && index == 0 {
            let SystemInfo { pydevd: Pydevd { using_cython } } = ready.connection.request::<SystemInfo>(()).await?;
            self.state.send_modify(|held| held.tracer = Some(if using_cython { Tracer::Compiled } else { Tracer::Pure }));
        }
        Ok(())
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
        let Err(cause) = async { core.handshake(core.connect().await?, request, configuration).await }.await else { return Ok(session) };
        core.quit.cancel();
        settled("drain adapter output", GRACE, core.drained.cancelled().map(Ok)).await;
        let cause = Arc::new(cause);
        core.shift(|held| (!held.phase.ended()).then(|| Phase::Failed(Arc::clone(&cause))));
        Err(Fault::Unstarted { cause, output: core.printed(0, false).lines }.into())
    }

    pub(crate) async fn release(&self, terminate: bool) -> Left { self.core.release(terminate).await }

    pub(crate) fn state(&self) -> Debuggee { self.core.state.borrow().clone() }

    pub(crate) fn stops(&self) -> u64 { self.core.state.borrow().stops }

    pub(crate) fn printed(&self, since: u64, own: bool) -> Printed { self.core.printed(since, own) }

    pub(crate) async fn settle(&self, after: Option<u64>, limit: Duration, report: impl Fn(Duration, Option<String>), cancelled: &CancellationToken) -> Phase {
        let ready = |held: &Debuggee| match (&held.phase, after) {
            (Phase::Stopped(stop), Some(after)) => stop.sequence > after,
            (Phase::Stopped(_) | Phase::Exited { code: _ } | Phase::Failed(_) | Phase::Detached, _) => true,
            (Phase::Starting | Phase::Running, _) => false,
        };
        let (mut states, began) = (self.core.state.subscribe(), time::Instant::now());
        let reported = tokio_stream::wrappers::IntervalStream::new(time::interval(Duration::from_secs(1))).for_each(|_| {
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

    // --- [INSPECTION]

    pub(crate) async fn stopped(&self, held: &Debuggee) -> Option<Result<Stopped, DerangError>> {
        let stop = held.phase.stopped()?;
        let program = held.programs.get(stop.program)?;
        let thrown = stop.event.thread_id.filter(|_| stop.event.reason == StoppedEventReason::Exception && program.can(Capability::ExceptionInfo));
        let read = async {
            let (frames, total) = program.frames(stop.event.thread_id, 0).await?;
            let frames = self.core.framed(0, frames);
            let focused = frames.iter().find(|frame| !frame.external).or_else(|| frames.first());
            let scopes = future::OptionFuture::from(focused.map(|frame| self.scopes(stop.program, program, frame.id))).await.transpose()?.unwrap_or_default();
            let reference = scopes.into_iter().find(|scope| !scope.expensive).map(|scope| scope.variables_reference).filter(|reference| *reference > 0);
            let locals = future::OptionFuture::from(reference.map(|reference| self.variables(stop.program, program, reference, None, None))).await.transpose()?.unwrap_or_default();
            let exception = future::OptionFuture::from(thrown.map(|thread_id| program.connection.request::<Thrown>(ExceptionInfoArguments { thread_id }))).await.transpose()?;
            let unsourced = frames.first().filter(|frame| frame.path.is_none()).and_then(|frame| frame.module.as_ref());
            let loaded = unsourced.and_then(|id| held.modules.iter().find(|module| &module.id == id)).cloned();
            let focus = focused.cloned();
            Ok(Stopped { frames, total, focus, locals, exception, loaded })
        };
        Some(read.await)
    }

    pub(crate) async fn frames(&self, target: Option<usize>, thread: Option<i64>, start: u64) -> Result<(Vec<Frame>, Option<u64>), DerangError> {
        let (program, _, stopped) = self.current(target)?;
        let (frames, total) = program.frames(thread.or(stopped), start).await?;
        Ok((self.core.framed(start, frames), total))
    }

    pub(crate) async fn scoped(&self, target: Option<usize>, thread: Option<i64>, frame: usize, scope: Option<&str>) -> Result<Vec<Scoped>, DerangError> {
        let (program, index, stopped) = self.current(target)?;
        let frame_id = program.frames(thread.or(stopped), 0).await?.0.into_iter().nth(frame).ok_or(DerangError::Absent { part: Part::Frame(frame) })?.id;
        let scopes = self.scopes(index, &program, frame_id).await?;
        let chosen = scopes.iter().filter(|held| scope.is_none_or(|name| held.name == name)).collect_vec();
        if let (Some(name), []) = (scope, chosen.as_slice()) {
            return Err(Retry::Scope { name: name.to_owned(), held: scopes.into_iter().map(|held| held.name).collect() }.into());
        }
        let read = stream::iter(chosen.into_iter().enumerate()).then(async |(position, held)| {
            let deferred = held.expensive || held.presentation_hint == Some(ScopePresentationHint::Registers) || held.variables_reference == 0 || (scope.is_none() && position > 0);
            let values = if deferred { None } else { Some(self.variables(index, &program, held.variables_reference, None, None).await?) };
            Ok::<_, DerangError>(Scoped { scope: held.clone(), values })
        });
        read.try_collect().await
    }

    pub(crate) async fn value(&self, target: Option<usize>, reference: u64, start: Option<u64>, count: Option<u64>) -> Result<Vec<Variable>, DerangError> {
        let (program, index, _) = self.current(target)?;
        self.rescoped(index, &program, reference).await?;
        self.variables(index, &program, reference, start, count).await
    }

    pub(crate) async fn threads(&self, target: Option<usize>) -> Result<(Vec<Thread>, Option<i64>), DerangError> {
        let (program, _, stopped) = self.current(target)?;
        Ok((program.connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads, stopped))
    }

    pub(crate) async fn modules(&self, target: Option<usize>) -> Result<Vec<Module>, DerangError> {
        let (program, _, _) = self.current(target)?;
        self.core.modules(&program).await
    }

    pub(crate) async fn exception(&self, target: Option<usize>, thread: Option<i64>) -> Result<Thrown, DerangError> {
        let (program, _, stopped) = self.current(target)?;
        let thread_id = thread.or(stopped).ok_or(DerangError::Absent { part: Part::Thread })?;
        program.connection.request::<Thrown>(ExceptionInfoArguments { thread_id }).await
    }

    pub(crate) async fn evaluate(&self, Evaluate { session: _, expression, frame, target, form }: Evaluate) -> Result<(Valued, Printed), DerangError> {
        let (program, index, stopped) = self.current(target)?;
        let thread = stopped.ok_or(DerangError::Running)?;
        let frame_id = program.frames(Some(thread), 0).await?.0.into_iter().nth(frame.unwrap_or_default()).map(|held| held.id);
        let (connection, mark) = (&program.connection, self.core.output.with_mut(|output| output.next));
        let (valued, console) = match form {
            Form::Set { value, reference: Some(reference) } => {
                program.needs([Capability::SetVariable])?;
                self.rescoped(index, &program, reference).await?;
                let set = connection.request::<requests::SetVariable>(SetVariableArguments { variables_reference: reference, name: expression, value, format: None }).await?;
                (Valued { value: set.value, kind: set.type_, reference: set.variables_reference.unwrap_or_default(), memory: set.memory_reference }, false)
            }
            Form::Set { value, reference: None } => {
                program.needs([Capability::SetExpression])?;
                let set = connection.request::<requests::SetExpression>(SetExpressionArguments { expression, value, frame_id, format: None }).await?;
                (Valued { value: set.value, kind: set.type_, reference: set.variables_reference.unwrap_or_default(), memory: set.memory_reference }, false)
            }
            Form::Evaluated { context } => {
                let (expression, asked) = match context {
                    Context::Repl => (format!("{}{expression}", self.core.adapter.language.profile().console), EvaluateArgumentsContext::Repl),
                    Context::Watch => (expression, EvaluateArgumentsContext::Watch),
                };
                let answer = connection.request::<requests::Evaluate>(EvaluateArguments { expression, frame_id, line: None, column: None, source: None, context: Some(asked), format: None }).await?;
                self.core.update(index, |own| own.origins.entry(answer.variables_reference).or_default().extend(frame_id));
                (Valued { value: answer.result, kind: answer.type_, reference: answer.variables_reference, memory: answer.memory_reference }, context == Context::Repl)
            }
        };
        Ok((valued, self.core.printed(mark, !console)))
    }

    // --- [BREAKPOINTS]

    pub(crate) async fn breakpoints(&self, Edit { session: _, add, remove, functions, exceptions, clear }: Edit) -> Result<(Vec<String>, Vec<String>), DerangError> {
        let (program, language) = (self.current(Some(0))?.0, self.core.adapter.language);
        let added = add.into_iter().map(|spec| Placed::of(language, spec)).collect::<Result<Vec<_>, _>>()?;
        let removed = remove.into_iter().map(|location| Place::of(language, location.file).map(|place| Anchor::Line(place, location.line))).collect::<Result<Vec<_>, _>>()?;
        let functions = functions.map(|listed| listed.into_iter().map(Placed::from).collect_vec());
        program.needs(iter::chain(&added, functions.iter().flatten()).flat_map(Placed::needs))?;
        program.known(exceptions.as_deref().unwrap_or_default())?;
        let before = self.core.state.borrow().registry.places();
        self.core.state.send_modify(|held| held.registry = held.registry.clone().edited(clear, &removed, added, functions, exceptions));
        let state = self.state();
        self.core.apply(&state.programs, &state.registry, &iter::chain(before, state.registry.places()).unique().collect_vec()).await?;
        Ok((self.core.armed(&program, self.core.state.borrow().registry.exceptions.as_deref()), program.filters()))
    }

    // --- [EXECUTION]

    pub(crate) async fn resume(&self, action: &Action, thread: Option<i64>, target: Option<usize>) -> Result<Option<(u64, Option<(Place, u32)>)>, DerangError> {
        let (after, (program, _, stopped)) = (self.stops(), self.current(target)?);
        let idle = self.core.state.borrow().phase.stopped().is_none();
        let until = match (action, idle) {
            (Action::Wait, _) => return Ok(Some((after, None))),
            (Action::Continue | Action::Next | Action::StepIn | Action::StepOut | Action::Until(_), true) => return Ok(None),
            (Action::Until(location), false) => Some((Place::of(self.core.adapter.language, location.file.clone())?, location.line)),
            (Action::Continue | Action::Next | Action::StepIn | Action::StepOut, false) | (Action::Pause, _) => None,
        };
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
            self.core.apply(&state.programs, &state.registry, slice::from_ref(place)).await?;
        }
        let (thread_id, connection) = (program.thread(thread.or(stopped)).await?, &program.connection);
        let resumed = match action {
            Action::Wait => false,
            Action::Continue | Action::Until(_) => connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None }).await.map(|_| true)?,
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
        self.core.apply(&state.programs, &state.registry, &[place]).await
    }

    pub(crate) async fn in_program(&self) -> Result<bool, DerangError> {
        let held = self.state();
        let stopped = held
            .phase
            .stopped()
            .filter(|_| self.core.adapter.language.profile().has(Feature::Internal))
            .and_then(|stop| held.programs.get(stop.program).map(|program| (program, stop.event.thread_id)));
        match stopped {
            Some((program, thread)) => Ok(program.frames(thread, 0).await?.0.first().is_some_and(|top| top.source.as_ref().is_some_and(|source| source.path.is_some()))),
            None => Ok(true),
        }
    }

    // --- [PROGRAMS]

    fn current(&self, target: Option<usize>) -> Result<(Program, usize, Option<i64>), DerangError> {
        let held = self.core.state.borrow();
        let stop = match &held.phase {
            Phase::Failed(cause) => return Err(DerangError::Failed { source: Arc::clone(cause) }),
            Phase::Exited { code } => return Err(DerangError::Exited { code: *code }),
            Phase::Detached => return Err(DerangError::Detached),
            Phase::Stopped(stop) => Some(stop),
            Phase::Starting | Phase::Running => None,
        };
        let index = target.or_else(|| stop.map(|stop| stop.program)).unwrap_or_else(|| held.programs.len().saturating_sub(1));
        let program = held.programs.get(index).cloned().ok_or(Fault::Program { index })?;
        Ok((program, index, stop.filter(|stop| stop.program == index).and_then(|stop| stop.event.thread_id)))
    }

    async fn scopes(&self, index: usize, program: &Program, frame_id: u64) -> Result<Vec<Scope>, DerangError> {
        let scopes = program.connection.request::<requests::Scopes>(ScopesArguments { frame_id }).await?.scopes;
        self.core.update(index, |own| scopes.iter().for_each(|scope| own.origins.entry(scope.variables_reference).or_default().extend([frame_id])));
        Ok(scopes)
    }

    async fn variables(&self, index: usize, program: &Program, reference: u64, start: Option<u64>, count: Option<u64>) -> Result<Vec<Variable>, DerangError> {
        let listed = program.connection.request::<requests::Variables>(VariablesArguments { variables_reference: reference, filter: None, start, count, format: None }).await?.variables;
        self.core.update(index, |own| {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn spelled(value: &impl Serialize) -> Option<String> {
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
