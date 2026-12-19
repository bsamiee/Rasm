use core::net::SocketAddr;
use core::sync::atomic::AtomicU64;
use core::time::Duration;
use core::{fmt, iter, mem};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::io;
use std::sync::{Arc, OnceLock, nonpoison};

use camino::{Utf8Path, Utf8PathBuf};
use dap_types::messages::Events;
use dap_types::{
    Capabilities, Module, ModuleEventReason, OutputEventCategory, Source, StackFrame, StackTraceArguments, StepInTargetsArguments, StoppedEvent, StoppedEventReason, ThreadEvent, ThreadEventReason,
    requests,
};
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use rasm_mcp::report::Row;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use tokio::sync::{Mutex, watch};
use tokio::time;
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::TaskTracker;
use uuid::Uuid;

use self::breakpoints::Registry;
use self::output::{Origin, Output};
use self::shutdown::{DetachOutcome, Ending, Released};
use self::stops::PreviousStop;
use crate::adapter::attach::ProcessObservation;
use crate::adapter::target::{Start, Target};
use crate::adapter::{Adapter, Language};
use crate::dap::Connection;
use crate::errors::{DerangError, Fault};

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

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema, derive_more::Display, derive_more::From)]
#[schemars(description = "Session id that session launch or attach answered")]
pub(crate) struct SessionId(Uuid);

#[derive(Debug, Clone, strum::Display, strum::EnumTryAs)]
#[strum(serialize_all = "lowercase")]
pub(crate) enum Phase {
    Starting,
    Running,
    Stopped(Arc<NEVec<Stop>>),
    Exited,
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

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, derive_more::Display)]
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
    debuggees: Vec<Arc<Debuggee>> = Vec::new(),
    progress: VecDeque<(usize, String, String)> = VecDeque::new(),
    exit: Option<u64> = None,
    announced: Option<SocketAddr> = None,
    output: Output,
    seen: Seen = Seen { .. },
    containers: BTreeMap<usize, inspection::References> = BTreeMap::new(),
}

#[derive(Debug, Clone)]
struct Seen {
    stop: u64 = 0,
    ended: bool = false,
    children: Vec<bool> = Vec::new(),
    previous: Option<Arc<PreviousStop>> = None,
}

#[derive(Debug, Clone)]
struct Debuggee {
    name: String,
    connection: Connection,
    capabilities: Capabilities,
    stage: Stage = Stage::Connected,
    ended: bool = false,
    revision: u64 = 0,
    pid: Option<u32> = None,
    threads: BTreeSet<i64> = BTreeSet::new(),
    modules: Vec<Module> = Vec::new(),
    edits: Arc<Mutex<()>>,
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
            Self::Exited | Self::Failed(_) | Self::Detached => true,
        }
    }

    fn stops(&self) -> impl Iterator<Item = &Stop> { self.try_as_stopped_ref().into_iter().flat_map(|stops| stops.iter()) }

    fn focus(&self, program: Option<usize>) -> Option<&Stop> {
        let rank = |stop: &&Stop| {
            let originating = stop.originating_thread_stopped();
            let cause = stop.cause.filter(|_| originating);
            let thrown = originating && cause.is_none() && stop.event.reason == StoppedEventReason::Exception;
            (cause >= Some(Cause::Breakpoint), thrown, cause.is_some(), originating, stop.sequence)
        };
        self.stops().filter(|stop| program.is_none_or(|index| stop.program == index)).max_by_key(rank)
    }

    fn resume(&mut self, program: usize, only: Option<(i64, &BTreeSet<i64>)>, through: u64) {
        *self = match mem::replace(self, Self::Running) {
            Self::Stopped(stops) => Arc::unwrap_or_clone(stops)
                .retain_mut(|stop| match (stop.program == program && stop.sequence <= through, only) {
                    (false, _) => true,
                    (true, None) => false,
                    (true, Some((thread, _))) if !stop.holds(thread) => true,
                    (true, Some((thread, known))) => {
                        stop.resumed.insert(thread);
                        stop.thread(known).is_some()
                    }
                })
                .map_or(Self::Running, |held| Self::Stopped(Arc::new(held))),
            phase @ (Self::Starting | Self::Running | Self::Exited | Self::Failed(_) | Self::Detached) => phase,
        };
    }
}

impl Stop {
    fn originating_thread_stopped(&self) -> bool { self.event.thread_id.is_none_or(|thread| self.holds(thread)) }

    fn holds(&self, thread: i64) -> bool { !self.resumed.contains(&thread) && (self.event.thread_id == Some(thread) || self.event.all_threads_stopped == Some(true)) }

    fn thread(&self, known: &BTreeSet<i64>) -> Option<i64> { self.event.thread_id.filter(|&id| self.holds(id)).or_else(|| known.iter().copied().find(|&id| self.holds(id))) }
}

macro_rules! require {
    ($adapter:expr, $field:ident $(, $needed:expr)?) => {
        ($adapter.capabilities.$field == Some(true) $(|| !($needed))?).ok_or_else(|| $crate::errors::Fault::Undeclared {
            wanted: Box::new(dap_types::Capabilities { $field: Some(true), ..dap_types::Capabilities::default() }),
        })
    };
}

impl Debuggee {
    fn declare(&mut self, update: impl FnOnce(Capabilities) -> Capabilities) {
        self.capabilities = update(mem::take(&mut self.capabilities));
        self.connection.declare(&self.capabilities);
    }

    fn accepts_breakpoints(&self) -> bool { self.stage >= Stage::Initialized && !self.ended && !self.connection.is_closed() }

    fn thread(&self, thread: Option<i64>) -> Result<i64, DerangError> { thread.or_else(|| self.threads.first().copied()).ok_or(DerangError::Thread) }

    async fn frames(&self, thread: Option<i64>, start: u64, count: Option<u64>) -> Result<(Vec<StackFrame>, Option<u64>), DerangError> {
        const FRAMES: u64 = 20;
        let asked = StackTraceArguments { thread_id: self.thread(thread)?, start_frame: Some(start), levels: Some(count.unwrap_or(FRAMES)), format: None };
        let answer = self.connection.request::<requests::StackTrace>(asked).await?;
        Ok((answer.stack_frames, answer.total_frames))
    }

    async fn step_target(&self, thread_id: i64, label: &str) -> Result<u64, DerangError> {
        require!(self, supports_step_in_targets_request)?;
        let frame_id = self.frame(Some(thread_id), 0).await?.id;
        let targets = self.connection.request::<requests::StepInTargets>(StepInTargetsArguments { frame_id }).await?.targets;
        let found = targets.iter().find(|target| target.label == label).map(|target| target.id);
        found.ok_or_else(|| Fault::Absent { given: label.to_owned(), held: targets.into_iter().map(|target| target.label).collect() }.into())
    }

    async fn frame(&self, thread: Option<i64>, frame: usize) -> Result<StackFrame, DerangError> {
        self.frames(thread, frame.saturating_cast(), Some(1)).await?.0.into_iter().next().ok_or(DerangError::Frame { frame })
    }
}

impl State {
    fn progress_message(&self, program: Option<usize>) -> Option<String> {
        self.progress.iter().rev().find(|&&(index, ..)| program.is_none() || program == Some(index)).map(|(_, _, message)| message.clone())
    }

    fn matches_revision(&self, program: usize, revision: u64) -> bool {
        !self.phase.ended() && self.debuggees.get(program).is_some_and(|own| !own.ended && own.revision == revision && !own.connection.is_closed())
    }

    fn invalidate(&mut self, index: usize) {
        self.debuggees.get_mut(index).map(Arc::make_mut).into_iter().for_each(|own| own.revision = own.revision.strict_add(1));
        self.containers.remove(&index);
    }

    fn finish(&mut self, index: usize) {
        self.debuggees.get_mut(index).map(Arc::make_mut).into_iter().for_each(|own| own.ended = true);
        self.phase.resume(index, None, self.stops);
        self.invalidate(index);
        self.progress.retain(|&(program, ..)| program != index);
    }

    fn disconnected(&mut self, index: usize, attached: bool, source: Option<Arc<io::Error>>) {
        match (index, &self.phase, self.exit) {
            (0, phase, _) if phase.ended() => (),
            (0, _, Some(_)) => self.phase = Phase::Exited,
            (0, phase, None) => {
                let suspension = attached.then_some(match phase {
                    Phase::Stopped(_) => Suspension::AtStop,
                    Phase::Starting | Phase::Running | Phase::Exited | Phase::Failed(_) | Phase::Detached => Suspension::Possible,
                });
                self.phase = Phase::Failed(Arc::new(DerangError::Died { suspension, source }));
            }
            _ => self.finish(index),
        }
    }

    fn heard(&mut self, index: usize, first_program: usize, target: &Target, event: Events) {
        match (self.debuggees.get_mut(index), event) {
            (Some(own), Events::Initialized(declared)) => {
                let own = Arc::make_mut(own);
                own.stage = own.stage.max(Stage::Initialized);
                declared.into_iter().for_each(|change| own.declare(|previous| previous.merge(change)));
            }
            (Some(own), Events::Capabilities(changed)) => Arc::make_mut(own).declare(|previous| previous.merge(changed.capabilities)),
            (Some(own), Events::Stopped(event)) if index >= first_program && !own.ended && !self.phase.ended() => {
                let entry = index == first_program && mem::take(&mut self.entry) && matches!(event.reason, StoppedEventReason::Entry | StoppedEventReason::Pause);
                let cause = self.registry.hit(index, event.hit_breakpoint_ids.as_deref().unwrap_or_default()).or_else(|| entry.then_some(Cause::Entry));
                Arc::make_mut(own).threads.extend(event.thread_id);
                self.invalidate(index);
                self.stops = self.stops.strict_add(1);
                let others = mem::replace(&mut self.phase, Phase::Running)
                    .try_as_stopped()
                    .map(Arc::unwrap_or_clone)
                    .into_iter()
                    .flatten()
                    .filter_map(|mut other| {
                        let same = (other.program, other.event.thread_id) == (index, event.thread_id);
                        match (same, other.event.all_threads_stopped, event.all_threads_stopped) {
                            (false, ..) => Some(other),
                            (true, Some(true), None | Some(false)) => {
                                other.resumed.extend(event.thread_id);
                                Some(other)
                            }
                            (true, ..) => None,
                        }
                    })
                    .collect();
                self.phase = Phase::Stopped(Arc::new(NEVec::from((Stop { event, program: index, cause, sequence: self.stops, .. }, others))));
            }
            (Some(own), Events::Continued(continued)) => {
                let only = (continued.all_threads_continued == Some(false)).then_some((continued.thread_id, &own.threads));
                self.phase.resume(index, only, self.stops);
                self.invalidate(index);
            }
            (Some(own), Events::Thread(ThreadEvent { reason: ThreadEventReason::Started, thread_id })) => Arc::make_mut(own).threads.extend([thread_id]),
            (Some(own), Events::Thread(ThreadEvent { reason: ThreadEventReason::Exited, thread_id })) => {
                Arc::make_mut(own).threads.remove(&thread_id);
                self.phase.resume(index, Some((thread_id, &own.threads)), self.stops);
                self.invalidate(index);
            }
            (Some(_), Events::Invalidated(_)) => self.invalidate(index),
            (Some(_), Events::Exited(exited)) if index == first_program => self.exit = Some(exited.exit_code),
            (Some(_), Events::Terminated(_)) if index == 0 && !self.phase.ended() => {
                self.phase = match (target, self.exit) {
                    (Target::Attach(_), None) => Phase::Detached,
                    (Target::Launch(_) | Target::Attach(_), _) => Phase::Exited,
                };
            }
            (Some(_), Events::Terminated(_)) if index > 0 => self.finish(index),
            (Some(own), Events::Output(output)) if output.category != Some(OutputEventCategory::Telemetry) => {
                let category = output.category.unwrap_or(OutputEventCategory::Console);
                let quiet = category == OutputEventCategory::Console && own.stage < Stage::Configured;
                let label = (category != OutputEventCategory::Stdout).then(|| wire_name(&category));
                let location = output.source.and_then(|source| source.path).zip(output.line).map(|(path, line)| format!("{path}:{line}"));
                self.output.record(Origin { program: Some(index), label, location, quiet }, &output.output);
            }
            (Some(_), Events::Breakpoint(changed)) => self.registry.changed(index, &changed),
            (Some(own), Events::Module(changed)) => {
                let own = Arc::make_mut(own);
                own.modules.retain(|module| module.id != changed.module.id);
                own.modules.extend((changed.reason != ModuleEventReason::Removed).then_some(changed.module));
            }
            (Some(own), Events::Process(process)) => Arc::make_mut(own).pid = own.pid.or_else(|| process.system_process_id.and_then(u64::checked_cast)),
            (Some(_), Events::ProgressStart(started)) => {
                self.progress.push_back((index, started.progress_id, iter::chain([started.title], started.message).join(": ")));
            }
            (Some(_), Events::ProgressUpdate(updated)) => {
                let active = self.progress.iter().rposition(|(program, id, _)| (*program, id) == (index, &updated.progress_id));
                active.zip(updated.message).and_then(|(position, message)| self.progress.remove(position).zip(Some(message))).into_iter().for_each(|((program, id, _), message)| {
                    self.progress.push_back((program, id, message));
                });
            }
            (Some(_), Events::ProgressEnd(ended)) => self.progress.retain(|(program, id, _)| (*program, id) != (index, &ended.progress_id)),
            _ => (),
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
struct StateWatch {
    held: nonpoison::Mutex<State>,
    changed: watch::Sender<()>,
}

impl StateWatch {
    fn send_modify<T>(&self, operation: impl FnOnce(&mut State) -> T) -> T {
        let result = self.held.with_mut(operation);
        self.changed.send_replace(());
        result
    }

    fn send_if_modified(&self, operation: impl FnOnce(&mut State) -> bool) -> bool {
        let changed = self.held.with_mut(operation);
        changed.then(|| self.changed.send_replace(()));
        changed
    }
}

#[derive(Debug)]
pub(crate) struct Core {
    pub(crate) id: SessionId,
    pub(crate) start: Start<Target>,
    adapter: Adapter,
    listener: Option<SocketAddr>,
    attached: Option<ProcessObservation>,
    state: StateWatch,
    reference_ids: Arc<AtomicU64>,
    released: watch::Sender<Option<Arc<Released>>>,
    ending: OnceLock<Ending>,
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

    pub(crate) fn read<T>(&self, reader: impl FnOnce(&State) -> T) -> T { reader(&self.state.held.lock()) }

    fn first_program(&self) -> usize { usize::from(self.start.language == Language::Javascript) }

    fn debuggee<T>(&self, index: usize, reader: impl FnOnce(&Arc<Debuggee>) -> T) -> Result<T, DerangError> {
        self.read(|held| held.debuggees.get(index).map(reader)).ok_or_else(|| Fault::Program { index }.into())
    }

    fn update(&self, index: usize, change: impl FnOnce(&mut Debuggee)) { self.state.send_if_modified(|held| held.debuggees.get_mut(index).map(Arc::make_mut).map(change).is_some()); }

    fn shift(&self, next: impl FnOnce(&State) -> Option<Phase>) -> bool { self.state.send_if_modified(|held| next(held).map(|phase| held.phase = phase).is_some()) }

    async fn until(&self, limit: Duration, mut ready: impl FnMut(&State) -> bool) -> Result<(), DerangError> {
        let mut states = self.state.changed.subscribe();
        let reached = time::timeout(limit, states.wait_for(|()| self.read(&mut ready))).await.map_err(|source| Fault::Handshake { limit, source })?;
        reached.map(drop).map_err(|watch::error::RecvError { .. }| DerangError::Died { suspension: None, source: None })
    }

    pub(crate) fn listener(&self) -> Option<Row> { self.listener.map(|address| Row::new(["listener"]).value(address)) }

    fn note(&self, line: impl fmt::Display) { self.state.send_modify(|held| held.output.record(Origin { label: Some(NAME.to_owned()), .. }, &format!("{line}\n"))); }

    // --- [LIFECYCLE]

    pub(crate) async fn release(&self, ending: Ending) -> DetachOutcome {
        let mut released = self.released.subscribe();
        let cached = released.borrow().is_some();
        self.ending.get_or_init(|| ending);
        self.closing.cancel();
        let result = released.wait_for(Option::is_some).await.map(|result| result.clone()).map_err(io::Error::other);
        match result {
            Ok(Some(result)) => result.outcome(cached).await,
            Ok(None) => DetachOutcome::Unread(Arc::new(DerangError::Detached)),
            Err(source) => DetachOutcome::Unread(Arc::new(source.into())),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn wire_name(value: &impl Serialize) -> String { fmt::from_fn(|formatter| value.serialize(formatter)).to_string() }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) mod breakpoints;
mod connection;
pub(crate) mod inspection;
mod output;
pub(crate) mod shutdown;
pub(crate) mod stops;
