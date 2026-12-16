use core::cmp::Ordering;
use core::error::Error;
use core::net::{Ipv4Addr, SocketAddr};
use core::num::NonZero;
use core::pin::pin;
use core::time::Duration;
use core::{fmt, future, iter, mem};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::error::Report;
use std::io;
use std::process::Stdio;
use std::sync::Arc;

use breakpoints::Registry;
use camino::{Utf8Path, Utf8PathBuf};
use dap_types::messages::{Events, Message};
use dap_types::requests::{self, Request as _};
use dap_types::{
    AttachRequestArguments, Capabilities, ConfigurationDoneArguments, ContinueArguments, DisconnectArguments, EvaluateArguments, EvaluateArgumentsContext, InitializeRequestArguments,
    InitializeRequestArgumentsPathFormat, LaunchRequestArguments, Module, ModuleEventReason, OutputEventCategory, PauseArguments, Source, StackFrame, StackTraceArguments,
    StartDebuggingRequestArguments, StartDebuggingRequestArgumentsRequest, StepInTargetsArguments, StoppedEvent, StoppedEventReason, TerminateArguments, ThreadEvent, ThreadEventReason,
    ThreadsArgument,
};
use futures::future::OptionFuture;
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::Row;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use stops::PreviousStop;
use tokio::io::{AsyncBufReadExt as _, AsyncRead, AsyncWrite, BufReader};
use tokio::net::{TcpStream, lookup_host};
use tokio::sync::{Mutex, OnceCell, watch};
use tokio::time;
use tokio_stream::wrappers::LinesStream;
use tokio_util::codec::FramedRead;
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::TaskTracker;

use crate::adapter::{Adapter, Language, Liveness, ProcessObservation, TargetProcess, Transport};
use crate::dap::{Connection, Framing};
use crate::tools::{AttachTarget, Ending, SessionId, Start, Target};
use crate::uxp::DeveloperTools;
use crate::{DerangError, Fault};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub(crate) enum Suspension {
    #[display("left suspended at its stop")]
    AtStop,
    #[display("may be left suspended")]
    Possible,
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
    Entry,
    Breakpoint,
    Until,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME: &str = env!("CARGO_PKG_NAME");
pub(crate) const HANDSHAKE: Duration = Duration::from_secs(60);
const GRACE: Duration = Duration::from_secs(3);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, strum::Display, strum::EnumTryAs)]
#[strum(serialize_all = "lowercase")]
pub(crate) enum Phase {
    Starting,
    Running,
    Stopped(NEVec<Stop>),
    Exited { code: Option<u64> },
    Failed(Arc<DerangError>),
    Detached,
}

#[derive(Debug, Clone)]
pub(crate) struct Stop {
    event: StoppedEvent,
    program: usize,
    cause: Option<Cause>,
    sequence: u64,
    resumed: BTreeSet<i64> = BTreeSet::new(),
}

#[derive(Debug, derive_more::Display)]
pub(crate) enum DetachOutcome {
    #[display("ended")]
    Ended,
    Live(Liveness),
    #[display("left running")]
    Unwatched,
    Suspension(Suspension),
    #[display("unread, {}", Report::new(_0))]
    Unread(Arc<DerangError>),
}

#[derive(Debug)]
enum Released {
    Ended,
    Unwatched,
    Unread(Arc<DerangError>),
    Process { observed: ProcessObservation, suspension: Option<Suspension>, resume_fault: Option<Arc<DerangError>> },
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display)]
pub(crate) enum SourcePath {
    File(Utf8PathBuf),
    Virtual(String),
}

#[derive(Debug)]
pub(crate) struct State {
    pub(crate) phase: Phase = Phase::Starting,
    pub(crate) registry: Registry,
    stops: u64 = 0,
    entry: bool,
    debuggees: Vec<Debuggee> = Vec::new(),
    progress: Option<String> = None,
    exit: Option<u64> = None,
    announced: Option<SocketAddr> = None,
    output: Output = Output { .. },
    seen: Seen = Seen { .. },
    containers: BTreeMap<(usize, u64), inspection::Container> = BTreeMap::new(),
}

#[derive(Debug, Clone)]
struct Seen {
    stop: u64 = 0,
    output: u64 = 0,
    ended: bool = false,
    children: Vec<bool> = Vec::new(),
    previous: Option<PreviousStop> = None,
}

#[derive(Debug, Clone)]
struct Debuggee {
    name: String,
    connection: Connection,
    capabilities: Capabilities,
    stage: Stage = Stage::Connected,
    pid: Option<u32> = None,
    threads: BTreeSet<i64> = BTreeSet::new(),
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

#[derive(Debug, Deserialize)]
struct ChildConfiguration {
    name: Option<String>,
    connect: Option<Connect>,
}

#[derive(Debug, Deserialize)]
struct Connect {
    host: Option<String>,
    port: u16,
}

impl SourcePath {
    fn of(language: Language, given: &str) -> Result<Self, DerangError> {
        match given.as_bytes() {
            [b'<', .., b'>'] if language == Language::Python => Ok(Self::Virtual(given.to_owned())),
            [b'<', .., b'>'] => Err(Fault::SourceName { name: given.to_owned(), language }.into()),
            _ => Ok(Self::File(given.into())),
        }
    }

    fn source(&self) -> Source {
        let path = self.to_string();
        let name = Utf8Path::new(&path).file_name().map(str::to_owned);
        Source { name, path: Some(path), source_reference: None, presentation_hint: None, origin: None, sources: None, adapter_data: None, checksums: None }
    }
}

impl Phase {
    const fn ended(&self) -> bool {
        match self {
            Self::Starting | Self::Running | Self::Stopped(_) => false,
            Self::Exited { .. } | Self::Failed(_) | Self::Detached => true,
        }
    }

    fn focus(&self, program: Option<usize>) -> Option<&Stop> {
        let rank = |stop: &&Stop| {
            let originating = stop.originating_thread_stopped();
            let cause = stop.cause.filter(|_| originating);
            let thrown = originating && cause.is_none() && stop.event.reason == StoppedEventReason::Exception;
            (cause >= Some(Cause::Breakpoint), thrown, cause.is_some(), originating, stop.sequence)
        };
        self.try_as_stopped_ref()?.iter().filter(|stop| program.is_none_or(|index| stop.program == index)).max_by_key(rank)
    }

    fn resume(&mut self, program: usize, only: Option<(i64, &BTreeSet<i64>)>, through: u64) {
        let resumed = self.try_as_stopped_ref().map(|stops| {
            let remaining = stops.iter().filter_map(|stop| match (stop.program == program && stop.sequence <= through, only) {
                (false, _) => Some(stop.clone()),
                (true, None) => None,
                (true, Some((thread, _))) if !stop.holds(thread) => Some(stop.clone()),
                (true, Some((thread, known))) => {
                    let resumed = Stop { resumed: iter::chain(stop.resumed.iter().copied(), [thread]).collect(), ..stop.clone() };
                    resumed.thread(known).is_some().then_some(resumed)
                }
            });
            NEVec::try_from_vec(remaining.collect()).map_or(Self::Running, Self::Stopped)
        });
        resumed.into_iter().for_each(|phase| *self = phase);
    }
}

impl Stop {
    fn originating_thread_stopped(&self) -> bool { self.event.thread_id.is_none_or(|thread| self.holds(thread)) }

    fn holds(&self, thread: i64) -> bool { !self.resumed.contains(&thread) && (self.event.thread_id == Some(thread) || self.event.all_threads_stopped == Some(true)) }

    fn thread(&self, known: &BTreeSet<i64>) -> Option<i64> { self.event.thread_id.filter(|&id| self.holds(id)).or_else(|| known.iter().copied().find(|&id| self.holds(id))) }
}

impl Debuggee {
    fn require(&self, wanted: &Capabilities) -> Result<(), DerangError> {
        (self.capabilities.merge(wanted.clone()) == self.capabilities).ok_or_else(|| Fault::Undeclared { wanted: Box::new(wanted.clone()) }.into())
    }

    fn admits(&self, registry: &Registry) -> Result<(), DerangError> {
        registry.capabilities().try_for_each(|wanted| self.require(&wanted))?;
        let stated = registry.exceptions.as_deref().unwrap_or_default();
        let declared = self.capabilities.exception_breakpoint_filters.iter().flatten().map(|held| held.filter.clone()).collect_vec();
        let unknown = stated.iter().map(|held| &held.filter).filter(|filter| !declared.contains(filter)).cloned().collect_vec();
        unknown.is_empty().ok_or_else(|| Fault::Absent { given: unknown.iter().join(", "), held: declared })?;
        let conditioned = stated.iter().any(|held| held.condition.is_some()) && self.capabilities.supports_exception_options != Some(true);
        self.require(&Capabilities { supports_exception_filter_options: conditioned.then_some(true), ..Capabilities::default() })
    }

    fn thread(&self, thread: Option<i64>) -> Result<i64, DerangError> { thread.or_else(|| self.threads.first().copied()).ok_or(DerangError::Thread) }

    async fn frames(&self, thread: Option<i64>, start: u64, count: Option<u64>) -> Result<(Vec<StackFrame>, Option<u64>), DerangError> {
        const FRAMES: u64 = 20;
        let asked = StackTraceArguments { thread_id: self.thread(thread)?, start_frame: Some(start), levels: Some(count.unwrap_or(FRAMES)), format: None };
        let answer = self.connection.request::<requests::StackTrace>(asked).await?;
        Ok((answer.stack_frames, answer.total_frames))
    }

    async fn step_target(&self, thread_id: i64, label: &str) -> Result<u64, DerangError> {
        self.require(&Capabilities { supports_step_in_targets_request: Some(true), ..Capabilities::default() })?;
        let frame_id = self.frame(Some(thread_id), 0).await?.id;
        let targets = self.connection.request::<requests::StepInTargets>(StepInTargetsArguments { frame_id }).await?.targets;
        let found = targets.iter().find(|target| target.label == label).map(|target| target.id);
        found.ok_or_else(|| Fault::Absent { given: label.to_owned(), held: targets.into_iter().map(|target| target.label).collect() }.into())
    }

    async fn frame(&self, thread: Option<i64>, frame: usize) -> Result<StackFrame, DerangError> {
        self.frames(thread, frame.saturating_cast(), Some(1)).await?.0.into_iter().next().ok_or(DerangError::Frame { frame })
    }
}

impl Line {
    fn row(&self, first_program: usize) -> Row {
        let program = self.origin.program.filter(|&program| program > first_program).map(|program| format!("program {program}"));
        Row::new(["output"]).value(self).facts(iter::chain(self.origin.location.clone(), program))
    }
}

impl Output {
    fn record(&mut self, origin: &Origin, text: &str) {
        const KEPT: usize = 4000;
        let buffered = iter::chain(self.partial.remove(origin), [anstream::adapter::strip_str(text).to_string()]).collect::<String>();
        let (complete, rest) = buffered.split_at(buffered.rfind('\n').map_or(0, |at| at + 1));
        self.partial.extend((!rest.is_empty()).then(|| (origin.clone(), rest.to_owned())));
        self.lines.extend(iter::zip(self.next.., complete.lines()).map(|(index, line)| Line { index, origin: origin.clone(), text: line.to_owned() }));
        self.next = self.lines.back().map_or(self.next, |last| last.index.strict_add(1));
        self.lines.retain_back(KEPT);
    }

    fn flush(&mut self) {
        mem::take(&mut self.partial).into_iter().for_each(|(origin, mut rest)| {
            rest.push('\n');
            self.record(&origin, &rest);
        });
    }
}

impl State {
    fn heard(&mut self, index: usize, first_program: usize, target: &Target, event: Events) {
        match (self.debuggees.get_mut(index), event) {
            (Some(own), Events::Initialized(declared)) => {
                own.stage = own.stage.max(Stage::Initialized);
                own.capabilities = own.capabilities.merge(declared.unwrap_or_default());
            }
            (Some(own), Events::Capabilities(changed)) => own.capabilities = own.capabilities.merge(changed.capabilities),
            (Some(own), Events::Stopped(event)) if index >= first_program && !self.phase.ended() => {
                let entry = index == first_program && mem::take(&mut self.entry) && matches!(event.reason, StoppedEventReason::Entry | StoppedEventReason::Pause);
                let cause = self.registry.hit(index, event.hit_breakpoint_ids.as_deref().unwrap_or_default()).or_else(|| entry.then_some(Cause::Entry));
                own.threads.extend(event.thread_id);
                self.containers.retain(|&(program, _), _| program != index);
                self.stops = self.stops.strict_add(1);
                let others = self.phase.try_as_stopped_ref().into_iter().flat_map(NEVec::iter).filter(|other| (other.program, other.event.thread_id) != (index, event.thread_id)).cloned().collect();
                self.phase = Phase::Stopped(NEVec::from((Stop { event, program: index, cause, sequence: self.stops, .. }, others)));
            }
            (Some(own), Events::Continued(continued)) => {
                let only = (continued.all_threads_continued == Some(false)).then_some((continued.thread_id, &own.threads));
                self.phase.resume(index, only, self.stops);
            }
            (Some(own), Events::Thread(ThreadEvent { reason: ThreadEventReason::Started, thread_id })) => own.threads.extend([thread_id]),
            (Some(own), Events::Thread(ThreadEvent { reason: ThreadEventReason::Exited, thread_id })) => {
                own.threads.remove(&thread_id);
                self.phase.resume(index, Some((thread_id, &own.threads)), self.stops);
            }
            (Some(_), Events::Exited(exited)) if index == first_program => self.exit = Some(exited.exit_code),
            (Some(_), Events::Terminated(_)) if index == 0 && !self.phase.ended() => {
                self.phase = match (target, self.exit) {
                    (Target::Attach(_), None) => Phase::Detached,
                    (Target::Launch(_) | Target::Attach(_), code) => Phase::Exited { code },
                };
            }
            (Some(_), Events::Terminated(_)) if index > 0 => self.phase.resume(index, None, self.stops),
            (Some(own), Events::Output(output)) if output.category != Some(OutputEventCategory::Telemetry) => {
                let category = output.category.unwrap_or(OutputEventCategory::Console);
                let quiet = category == OutputEventCategory::Console && own.stage < Stage::Configured;
                let label = (category != OutputEventCategory::Stdout).then(|| wire_name(&category));
                let location = output.source.and_then(|source| source.path).zip(output.line).map(|(path, line)| format!("{path}:{line}"));
                self.output.record(&Origin { program: Some(index), label, location, quiet }, &output.output);
            }
            (Some(_), Events::Breakpoint(changed)) => self.registry.changed(index, &changed),
            (Some(own), Events::Module(changed)) => {
                own.modules.retain(|module| module.id != changed.module.id);
                own.modules.extend((changed.reason != ModuleEventReason::Removed).then_some(changed.module));
            }
            (Some(own), Events::Process(process)) => own.pid = own.pid.or_else(|| process.system_process_id.and_then(u64::checked_cast)),
            (Some(_), Events::ProgressStart(started)) => self.progress = Some(iter::chain([started.title], started.message).join(": ")),
            (Some(_), Events::ProgressUpdate(updated)) => self.progress = updated.message.or_else(|| self.progress.take()),
            (Some(_), Events::ProgressEnd(_)) => self.progress = None,
            _ => (),
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Core {
    pub(crate) id: SessionId,
    pub(crate) start: Start<Target>,
    adapter: Adapter,
    state: watch::Sender<State>,
    released: OnceCell<Released>,
    closing: CancellationToken,
    quit: CancellationToken,
    spawned: TaskTracker,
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

    fn first_program(&self) -> usize { usize::from(self.adapter.language == Language::Javascript) }

    fn debuggee<T>(&self, index: usize, reader: impl FnOnce(&Debuggee) -> T) -> Result<T, DerangError> {
        self.read(|held| held.debuggees.get(index).map(reader)).ok_or_else(|| Fault::Program { index }.into())
    }

    fn update(&self, index: usize, change: impl FnOnce(&mut Debuggee)) { self.state.send_if_modified(|held| held.debuggees.get_mut(index).map(change).is_some()); }

    fn shift(&self, next: impl FnOnce(&State) -> Option<Phase>) -> bool { self.state.send_if_modified(|held| next(held).map(|phase| held.phase = phase).is_some()) }

    async fn until(&self, limit: Duration, ready: impl FnMut(&State) -> bool) -> Result<(), DerangError> {
        let mut states = self.state.subscribe();
        let reached = time::timeout(limit, states.wait_for(ready)).await.map_err(|source| Fault::Handshake { limit, source })?;
        reached.map(drop).map_err(|watch::error::RecvError { .. }| DerangError::Died { suspension: None, source: None })
    }

    pub(crate) fn listener(&self) -> Option<Row> {
        match &self.adapter.transport {
            Transport::Tcp(address) => matches!(self.start.target, Target::Attach(AttachTarget::Pid(_))).then(|| Row::new(["listener"]).value(address)),
            Transport::Process { .. } => None,
        }
    }

    fn note(&self, line: impl fmt::Display) { self.state.send_modify(|held| held.output.record(&Origin { label: Some(NAME.to_owned()), .. }, &format!("{line}\n"))); }

    // --- [EVENTS]

    fn listen(self: &Arc<Self>, reader: impl AsyncRead + Send + 'static, writer: impl AsyncWrite + Send + 'static, name: String) -> usize {
        let connection = Connection::open(writer, &self.tracker);
        let mut index = 0;
        self.state.send_modify(|held| {
            index = held.debuggees.len();
            held.debuggees.push(Debuggee { name, connection: connection.clone(), capabilities: Capabilities::default(), edits: Arc::default(), .. });
        });
        let (owner, answering, first_program) = (self.clone(), connection.clone(), self.first_program());
        let received = FramedRead::new(reader, Framing).try_for_each(move |frame| {
            match frame {
                Ok(Message::Event(event)) => {
                    let terminated = index == 0 && matches!(*event, Events::Terminated(_));
                    owner.state.send_modify(|held| held.heard(index, first_program, &owner.start.target, *event));
                    terminated.then_some(&owner.closing).into_iter().for_each(CancellationToken::cancel);
                }
                Ok(Message::Request(asked)) => {
                    let started = asked.arguments.as_ref().filter(|_| asked.command == requests::StartDebugging::COMMAND).map(serde_path_to_error::deserialize::<_, StartDebuggingRequestArguments>);
                    let (child, refusal) = match started {
                        Some(Ok(request)) => (Some(request), None),
                        Some(Err(undecoded)) => (None, Some(format!("undecodable: {}", Report::new(undecoded)))),
                        None => (None, Some(format!("{NAME} answers no {}", asked.command))),
                    };
                    answering.respond(&asked, refusal).unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), command = asked.command, "reverse request unanswered"));
                    child.into_iter().for_each(|child| drop(owner.tracker.spawn(owner.clone().adopt(child))));
                }
                Ok(Message::Response(response)) => answering.answer(response),
                Err(undecoded) => tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(undecoded), "adapter message undecodable"),
            }
            future::ready(Ok(()))
        });
        let watcher = self.clone();
        self.tracker.spawn(async move {
            let source = tokio::select! {
                closed = connection.closed() => closed,
                read = received => read.err().map(Arc::new),
            };
            connection.close(source.clone());
            let attached = matches!(watcher.start.target, Target::Attach(_));
            let died = |held: &State| {
                let suspension = match (attached, &held.phase) {
                    (false, _) => None,
                    (true, Phase::Stopped(_)) => Some(Suspension::AtStop),
                    (true, Phase::Starting | Phase::Running | Phase::Exited { .. } | Phase::Failed(_) | Phase::Detached) => Some(Suspension::Possible),
                };
                (!held.phase.ended()).then(|| Phase::Failed(Arc::new(DerangError::Died { suspension, source: source.clone() })))
            };
            match index {
                0 => _ = watcher.shift(died),
                _ => watcher.state.send_modify(|held| held.phase.resume(index, None, held.stops)),
            }
            (index == 0).then_some(&watcher.closing).into_iter().for_each(CancellationToken::cancel);
        });
        index
    }

    async fn adopt(self: Arc<Self>, StartDebuggingRequestArguments { configuration, request }: StartDebuggingRequestArguments) {
        let opened = async {
            let ChildConfiguration { name, connect } = serde_path_to_error::deserialize(&configuration).map_err(|source| Fault::Configuration { source })?;
            let address = match connect {
                Some(Connect { host, port }) => lookup_host((host.unwrap_or_else(|| Ipv4Addr::LOCALHOST.to_string()), port)).await?.next(),
                None => self.read(|held| held.announced),
            };
            let program = self.dial(address.ok_or(Fault::Unaddressed)?, name.unwrap_or_else(|| "child".to_owned())).await?;
            self.handshake(program, request, configuration).await
        };
        let failed = opened.await.err().map(Arc::new);
        let unreported = failed.filter(|cause| !self.shift(|held| matches!(held.phase, Phase::Starting).then(|| Phase::Failed(cause.clone()))));
        unreported.into_iter().for_each(|cause| self.note(format_args!("child failed: {}", Report::new(&cause))));
    }

    // --- [LIFECYCLE]

    pub(crate) async fn release(&self, ending: Ending) -> DetachOutcome {
        let cached = self.released.get();
        match self.released.get_or_init(|| self.end(ending)).await {
            Released::Ended => DetachOutcome::Ended,
            Released::Unwatched => DetachOutcome::Unwatched,
            Released::Unread(error) => DetachOutcome::Unread(error.clone()),
            Released::Process { observed, suspension, resume_fault } => {
                let current = OptionFuture::from(cached.map(|_| observed.refresh())).await.unwrap_or(Ok(Some(*observed)));
                match (current, resume_fault, suspension) {
                    (Ok(None), ..) => DetachOutcome::Ended,
                    (Err(error), ..) => DetachOutcome::Unread(Arc::new(error)),
                    (Ok(Some(_)), Some(error), _) => DetachOutcome::Unread(error.clone()),
                    (Ok(Some(_)), None, Some(suspension)) => DetachOutcome::Suspension(*suspension),
                    (Ok(Some(ProcessObservation { liveness, .. })), None, None) => DetachOutcome::Live(liveness),
                }
            }
        }
    }

    async fn end(&self, ending: Ending) -> Released {
        async fn attempt<T, E>(step: &'static str, work: Option<impl Future<Output = Result<T, E>>>) -> Option<T>
        where E: Error {
            let ended = time::timeout(GRACE, work?).await.inspect_err(|_elapsed| tracing::debug!(step, "teardown step timed out")).ok()?;
            ended.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), step, "teardown step failed")).ok()
        }
        let ends = match ending {
            Ending::Terminate => true,
            Ending::Detach => matches!(self.start.target, Target::Launch(_)),
        };
        let (phase, debuggees) = self.read(|held| (held.phase.clone(), held.debuggees.clone()));
        let live = self.shift(|held| (!held.phase.ended()).then_some(Phase::Detached));
        let pid = match &self.start.target {
            Target::Attach(AttachTarget::Pid(pid)) => Some(*pid),
            Target::Launch(_)
            | Target::Attach(AttachTarget::Address(_) | AttachTarget::Websocket(_) | AttachTarget::Uxp(_) | AttachTarget::Specifier(_) | AttachTarget::Wait(_) | AttachTarget::Core { .. }) =>
                debuggees.get(self.first_program()).and_then(|debuggee| debuggee.pid),
        };
        let cleared = Registry::empty();
        let released = stream::iter(debuggees.iter().enumerate().rev().filter(|(_, debuggee)| !debuggee.connection.is_closed()));
        released
            .for_each(async |(index, Debuggee { connection, capabilities, threads, .. })| {
                let stopped = phase.focus(Some(index)).and_then(|stop| stop.thread(threads)).filter(|_| live && !ends);
                let closed = self.adapter.release.filter(|_| live && !ends && index == self.first_program());
                let disconnect = DisconnectArguments { restart: Some(false), terminate_debuggee: Some(ends), suspend_debuggee: Some(false) };
                attempt("clear breakpoints", live.then(|| breakpoints::apply(self, index, None, Some(&cleared)))).await;
                attempt("continue", stopped.map(|thread_id| connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None }))).await;
                let context = Some(EvaluateArgumentsContext::Repl);
                let evaluate = closed.map(|expression| EvaluateArguments { expression: expression.to_owned(), frame_id: None, line: None, column: None, source: None, context, format: None });
                attempt("release", evaluate.map(|arguments| connection.request::<requests::Evaluate>(arguments))).await;
                let terminates = live && ends && capabilities.supports_terminate_request == Some(true);
                attempt("terminate", terminates.then(|| connection.request::<requests::Terminate>(TerminateArguments { restart: None }))).await;
                attempt("disconnect", Some(connection.request::<requests::Disconnect>(disconnect))).await;
                connection.close(None);
            })
            .await;
        self.quit.cancel();
        self.spawned.close();
        self.spawned.wait().await;
        let ended = ends || matches!(phase, Phase::Exited { .. });
        let exited = OptionFuture::from(pid.map(|pid| attempt("program exit", NonZero::new(pid).filter(|_| ends).map(rasm_process::exited)))).await;
        let suspension = match &phase {
            Phase::Failed(failed) if let DerangError::Died { suspension: Some(suspension), .. } = failed.as_ref() => Some(*suspension),
            Phase::Failed(_) => self.adapter.language.profile().refused,
            Phase::Starting | Phase::Running | Phase::Stopped(_) | Phase::Exited { .. } | Phase::Detached => None,
        };
        match (pid, exited.flatten().map(drop), ended) {
            (None, _, true) | (Some(_), Some(()), _) => Released::Ended,
            (None, _, false) => Released::Unwatched,
            (Some(pid), None, _) => {
                let observed = TargetProcess::observe(pid).await;
                let halted = observed.as_ref().ok().copied().flatten().filter(|held| !ends && held.liveness == Liveness::Stopped);
                let resumed = cfg_select! {
                    unix => OptionFuture::from(halted.map(ProcessObservation::continued)).await,
                    _ => halted.and(None),
                };
                match (observed, resumed) {
                    (Err(error), _) | (Ok(_), Some(Ok(Err(error)))) => Released::Unread(Arc::new(error)),
                    (Ok(None), _) | (Ok(_), Some(Ok(Ok(None)))) => Released::Ended,
                    (Ok(Some(observed)), None) | (Ok(_), Some(Ok(Ok(Some(observed))))) => Released::Process { observed, suspension, resume_fault: None },
                    (Ok(Some(observed)), Some(Err(fault))) => Released::Process { observed, suspension, resume_fault: Some(Arc::new(fault)) },
                }
            }
        }
    }

    async fn dial(self: &Arc<Self>, address: SocketAddr, name: String) -> Result<usize, DerangError> {
        let (reader, writer) = TcpStream::connect(address).await.map_err(|source| Fault::Connect { address, source })?.into_split();
        Ok(self.listen(reader, writer, name))
    }

    async fn connect(self: &Arc<Self>) -> Result<usize, DerangError> {
        let name = self.adapter.transport.to_string();
        let reached = match &self.adapter.transport {
            Transport::Tcp(address) => Either::Left(*address),
            Transport::Process { invocation, server } => {
                let environment = &self.adapter.environment;
                let mut command = invocation.command(environment);
                command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
                let refused = |source: io::Error| Fault::Tool { invocation: Box::new(invocation.clone()), folder: environment.folder.clone(), source };
                let mut child = rasm_process::grouped(command, GRACE).map_err(refused)?;
                let (pipes, stderr) = (child.stdin().take().zip(child.stdout().take()), child.stderr().take());
                let (owner, adapter) = (self.clone(), Origin { label: Some("adapter".to_owned()), quiet: true, .. });
                let record_stderr = move |line: &str| owner.state.send_modify(|held| held.output.record(&adapter, &format!("{line}\n")));
                let printing = OptionFuture::from(stderr.map(|stderr| rasm_process::lines(stderr, 65_536, record_stderr)));
                let limit = server.as_ref().map_or(GRACE, |_| Duration::ZERO);
                let reaped = rasm_process::reap(child, GRACE, self.quit.clone().cancelled_owned().map(move |()| limit), printing).map_ok(drop);
                self.tracker.spawn(self.spawned.track_future(reaped.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter unreaped"))));
                let (stdin, stdout) = pipes.ok_or_else(|| refused(io::ErrorKind::BrokenPipe.into()))?;
                match server {
                    None => Either::Right((stdout, stdin)),
                    Some((announcement, _)) => {
                        drop(stdin);
                        let mut stdout_lines = LinesStream::new(BufReader::new(stdout).lines());
                        let parsed = |line: String| future::ready(line.strip_prefix(announcement).map(str::parse::<SocketAddr>).transpose().map_err(io::Error::other));
                        let found = time::timeout(HANDSHAKE, stdout_lines.by_ref().try_filter_map(parsed).try_next()).await.map_err(io::Error::from).flatten();
                        let address = found.transpose().unwrap_or_else(|| Err(io::ErrorKind::UnexpectedEof.into())).map_err(refused)?;
                        let drained = stdout_lines.try_for_each(|_| future::ready(Ok(())));
                        self.tracker.spawn(drained.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter output unread")));
                        self.state.send_modify(|held| held.announced = Some(address));
                        Either::Left(address)
                    }
                }
            }
        };
        match reached {
            Either::Left(address) => self.dial(address, name).await,
            Either::Right((stdout, stdin)) => Ok(self.listen(stdout, stdin, name)),
        }
    }

    async fn handshake(&self, index: usize, request: StartDebuggingRequestArgumentsRequest, configuration: Value) -> Result<(), DerangError> {
        let connection = self.debuggee(index, |own| own.connection.clone())?;
        let initialize = InitializeRequestArguments {
            client_id: Some(NAME.to_owned()),
            client_name: Some(NAME.to_owned()),
            adapter_id: self.adapter.language.profile().kind.to_owned(),
            locale: None,
            lines_start_at1: Some(true),
            columns_start_at1: Some(true),
            path_format: Some(InitializeRequestArgumentsPathFormat::Path),
            supports_variable_type: Some(true),
            supports_variable_paging: Some(true),
            supports_run_in_terminal_request: Some(false),
            supports_memory_references: Some(false),
            supports_progress_reporting: Some(true),
            supports_invalidated_event: Some(false),
            supports_memory_event: Some(false),
            supports_args_can_be_interpreted_by_shell: Some(false),
            supports_start_debugging_request: Some(true),
            supports_ansistyling: Some(false),
        };
        let declared = connection.request::<requests::Initialize>(initialize).await?;
        connection.declare(&declared);
        self.update(index, |own| own.capabilities = own.capabilities.merge(declared));
        let mut started = pin!(OptionFuture::from(Some(match request {
            StartDebuggingRequestArgumentsRequest::Launch => connection.request::<requests::Launch>(LaunchRequestArguments { raw: configuration }).left_future(),
            StartDebuggingRequestArgumentsRequest::Attach => connection.request::<requests::Attach>(AttachRequestArguments { raw: configuration }).right_future(),
        })));
        let initialized = |held: &State| held.phase.ended() || held.debuggees.get(index).is_some_and(|own| own.stage >= Stage::Initialized);
        tokio::select! {
            answered = started.as_mut() => {
                answered.transpose()?;
                started.set(OptionFuture::default());
                self.until(HANDSHAKE, initialized).await?;
            }
            waited = self.until(Duration::MAX, initialized) => waited?,
        }
        let role = index.cmp(&self.first_program());
        let program = role != Ordering::Less;
        let stopped = |held: &State| held.phase.ended() || held.phase.focus(Some(index)).is_some();
        let configured = async {
            let configures = self.read(|held| {
                let ready = held.debuggees.get(index).ok_or(Fault::Program { index })?;
                program.then(|| ready.admits(&held.registry)).transpose()?;
                Ok::<_, DerangError>(ready.capabilities.supports_configuration_done_request == Some(true))
            })?;
            OptionFuture::from(program.then(|| breakpoints::apply(self, index, None, None))).await.transpose()?;
            OptionFuture::from(configures.then(|| connection.request::<requests::ConfigurationDone>(ConfigurationDoneArguments {}))).await.transpose()?;
            self.update(index, |own| own.stage = Stage::Configured);
            started.await.transpose()?;
            let threads = match OptionFuture::from(program.then(|| connection.request::<requests::Threads>(ThreadsArgument {}))).await.transpose() {
                Err(DerangError::Fault(Fault::Refused { .. })) | Ok(None) => Ok(Vec::new()),
                Ok(Some(answer)) => Ok(answer.threads),
                Err(error) => Err(error),
            }?;
            self.update(index, |own| own.threads.extend(threads.iter().map(|thread| thread.id)));
            let stopping = role == Ordering::Equal && self.adapter.language.profile().pauses_on_attach && self.start.stop_on_entry && matches!(self.start.target, Target::Attach(_));
            let pausing = stopping && !self.read(stopped);
            let paused = pausing.then_some(async {
                let thread_id = self.debuggee(index, |own| own.thread(None))??;
                connection.request::<requests::Pause>(PauseArguments { thread_id }).await
            });
            OptionFuture::from(paused).await.transpose()?;
            OptionFuture::from(stopping.then(|| self.until(HANDSHAKE, stopped))).await.transpose()?;
            self.shift(|held| (program && matches!(held.phase, Phase::Starting)).then_some(Phase::Running));
            Ok(())
        };
        if self.read(|held| held.phase.ended()) { Ok(()) } else { configured.await }
    }
}

impl Session {
    pub(crate) async fn open(id: SessionId, start: Start<Target>, caller: &Utf8Path, registry: Registry, tracker: &TaskTracker, tools: &DeveloperTools) -> Result<(Self, Vec<Row>), DerangError> {
        let spawned = TaskTracker::new();
        let (prepared, request) = match &start.target {
            Target::Launch(launch) => (Adapter::for_launch(&start, launch, caller, &registry.places()).await, StartDebuggingRequestArgumentsRequest::Launch),
            Target::Attach(attached) => (Adapter::for_attach(&start, attached, caller, tracker, &spawned, tools).await, StartDebuggingRequestArgumentsRequest::Attach),
        };
        let (adapter, configuration) = match prepared {
            Ok(prepared) => Ok(prepared),
            Err(error) => {
                spawned.close();
                spawned.wait().await;
                Err(error)
            }
        }?;
        let (rows, adapter, entry) = (adapter.rows, Adapter { rows: Vec::new(), ..adapter }, start.stop_on_entry);
        let core = Arc::new(Core {
            id,
            start,
            adapter,
            state: watch::Sender::new(State { registry, entry, .. }),
            released: OnceCell::new(),
            closing: CancellationToken::new(),
            quit: CancellationToken::new(),
            spawned,
            tracker: tracker.clone(),
        });
        let supervised = core.clone();
        tracker.spawn(core.closing.clone().cancelled_owned().then(async move |()| {
            supervised.released.get_or_init(|| supervised.end(Ending::Detach)).await;
        }));
        let session = Self { core: core.clone(), _closing: Arc::new(core.closing.clone().drop_guard()) };
        let connected = async {
            core.handshake(core.connect().await?, request, configuration).await?;
            core.until(HANDSHAKE, |held| !matches!(held.phase, Phase::Starting)).await?;
            core.read(|held| match &held.phase {
                Phase::Failed(cause) => Err(cause.clone()),
                Phase::Starting | Phase::Running | Phase::Stopped(_) | Phase::Exited { .. } | Phase::Detached => Ok(()),
            })
        };
        let connected = time::timeout(HANDSHAKE, connected).await.map_err(|source| Arc::new(Fault::Handshake { limit: HANDSHAKE, source }.into())).flatten();
        match connected {
            Ok(()) => Ok((session, rows)),
            Err(cause) => {
                core.shift(|held| (!held.phase.ended()).then(|| Phase::Failed(cause.clone())));
                let outcome = core.release(Ending::Detach).await;
                core.state.send_modify(|held| held.output.flush());
                let output = core.read(|held| held.output.lines.iter().map(ToString::to_string).collect());
                Err(Fault::Unstarted { cause, output, outcome }.into())
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn wire_name(value: &impl Serialize) -> String { fmt::from_fn(|formatter| value.serialize(formatter)).to_string() }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) mod breakpoints;
pub(crate) mod inspection;
pub(crate) mod stops;
