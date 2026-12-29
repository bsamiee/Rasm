use core::mem::DropGuard;
use core::ops::Range;
use core::{fmt, iter};
use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::error::Report;
use std::io;
use std::sync::Arc;

use dap_types::requests::{self, Request as _};
use dap_types::{
    BreakpointEvent, BreakpointEventReason, BreakpointReason, DataBreakpoint, DataBreakpointAccessType, DataBreakpointInfoArguments, FunctionBreakpoint, SetBreakpointsArguments,
    SetDataBreakpointsArguments, SetFunctionBreakpointsArguments, SourceBreakpoint,
};
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, EitherOrBoth, Itertools as _};
use nonempty_collections::NEVec;
use rasm_mcp::report::Row;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use self::exceptions::ExceptionBindings;
use super::inspection::{self, Demand, Selection};
use super::{Cause, Core, Debuggee, SessionId, SourcePath, State, Stop, wire_name};
use crate::adapter::Language;
use crate::adapter::target::{Start, Target};
use crate::errors::{DerangError, Fault};

// --- [MODULES] -------------------------------------------------------------------------

mod exceptions;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SPECIFICATIONS]

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
struct BreakpointSource {
    #[schemars(description = "Absolute source path, or a source a frame or sources row names by URL or angle-bracket name (<string>, <node_internals>/main.js), which takes line alone")]
    file: String,
    #[schemars(description = "Logpoint: print this message, {expression} interpolated, in place of stopping")]
    log: Option<String>,
    #[serde(flatten)]
    location: SourceLocation,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
enum SourceLocation {
    Number {
        line: u32,
        #[schemars(description = "Column of one function or lambda among several on the line, for JavaScript and C#; native and Python lambdas stop by line alone")]
        column: Option<u32>,
    },
    Statement {
        #[schemars(description = "Text of the line to stop on, or a distinctive part of it, matched against the file as it is now")]
        statement: String,
        #[schemars(description = "Occurrence of statement nearest this line wins when the text occurs more than once")]
        near: Option<u32>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, JsonSchema)]
struct Watchpoint {
    #[schemars(description = "Variable whose memory to watch from a stop (breakpoints.add only); stops the program on access")]
    watch: String,
    #[schemars(description = "Ref of the scope or structured value holding watch")]
    reference: u64,
    #[schemars(description = "Access that stops the program; the adapter's default when absent")]
    access: Option<DataBreakpointAccessType>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, JsonSchema, strum::EnumTryAs)]
#[serde(untagged)]
#[schemars(rename = "BreakpointTarget")]
enum BreakpointTarget<S = BreakpointSource, D = Watchpoint, F = String> {
    Source(S),
    Function {
        #[schemars(description = "Function to stop on entering, named as the adapter resolves it")]
        function: F,
    },
    Data(D),
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct BreakpointSpec {
    #[serde(flatten)]
    target: BreakpointTarget,
    #[schemars(description = "Stop only when this expression is true")]
    condition: Option<String>,
    #[schemars(description = "Stop on this hit count in the adapter's own syntax: an expression such as >=5 or %2 for debugpy, js-debug, and CodeLLDB, a count for lldb-dap and DNCDbg")]
    hit: Option<String>,
}

impl BreakpointSpec {
    pub(crate) fn without_stop(&self) -> Result<(), Fault> { self.target.try_as_data_ref().map_or(Ok(()), |data| Err(Fault::Unwatched { watch: data.watch.clone() })) }
}

#[derive(Debug, Deserialize, JsonSchema)]
pub(crate) struct Edit {
    pub(crate) session: SessionId,
    #[serde(default)]
    add: Vec<BreakpointSpec>,
    #[serde(default)]
    #[schemars(description = "Targets to remove, using file and line or statement, function, or watch with reference and access")]
    remove: Vec<BreakpointTarget>,
    #[schemars(description = "Replaces the armed exception filters")]
    exceptions: Option<Vec<ExceptionFilter>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Location {
    #[schemars(description = "Absolute source path, or for Python a source name in angle brackets")]
    pub(crate) file: String,
    pub(crate) line: u32,
}

// --- [RESOLUTION]

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct Position {
    place: Arc<SourcePath>,
    line: u64,
    column: Option<u64>,
}

impl Position {
    async fn of(language: Language, source: &BreakpointSource) -> Result<Self, DerangError> {
        let place = SourcePath::of(language, &source.file)?;
        let (line, column) = match (&source.location, &place) {
            (SourceLocation::Number { line, column }, SourcePath::File(_) | SourcePath::Virtual(_)) => Ok((*line, *column)),
            (SourceLocation::Statement { .. }, SourcePath::Virtual(name)) => Err(Fault::Named { name: name.clone() }),
            (SourceLocation::Statement { statement, near }, SourcePath::File(path)) => {
                let (text, wanted) = (fs_err::tokio::read_to_string(path).await?, statement.trim());
                let holding = iter::zip(1_u32.., text.lines().map(str::trim)).filter(|(_, line)| line.contains(wanted));
                let lines = holding.max_set_by_key(|(_, line)| *line == wanted).into_iter().map(|(number, _)| number).collect_vec();
                let nearest = lines.iter().copied().min_by_key(|line| near.map(|near| line.abs_diff(near))).filter(|_| near.is_some() || lines.len() == 1);
                let line = nearest.ok_or_else(|| Fault::Statement { statement: wanted.to_owned(), file: path.clone(), lines })?;
                Ok((line, None))
            }
        }?;
        Ok(Self { place: Arc::new(place), line: u64::from(line), column: column.map(u64::from) })
    }
}

#[derive(Debug, Clone)]
pub(super) struct Definition {
    target: BreakpointTarget<(Position, BreakpointSource), (Watchpoint, Option<(usize, String)>)>,
    condition: Option<String>,
    hit: Option<String>,
}

impl Definition {
    async fn of(language: Language, BreakpointSpec { target, condition, hit }: BreakpointSpec) -> Result<Self, DerangError> {
        let target = match target {
            BreakpointTarget::Source(source) => BreakpointTarget::Source((Position::of(language, &source).await?, source)),
            BreakpointTarget::Function { function } => BreakpointTarget::Function { function },
            BreakpointTarget::Data(watch) => BreakpointTarget::Data((watch, None)),
        };
        Ok(Self { target, condition, hit })
    }

    fn group(&self) -> Group {
        match &self.target {
            BreakpointTarget::Source((at, _)) => Group::Source(at.place.clone()),
            BreakpointTarget::Function { .. } => Group::Function,
            BreakpointTarget::Data(_) => Group::Data,
        }
    }

    fn identity(&self, active: usize) -> BreakpointTarget<&Position, (&Watchpoint, usize), &str> {
        match &self.target {
            BreakpointTarget::Source((at, _)) => BreakpointTarget::Source(at),
            BreakpointTarget::Function { function } => BreakpointTarget::Function { function },
            BreakpointTarget::Data((watch, binding)) => BreakpointTarget::Data((watch, binding.as_ref().map_or(active, |&(program, _)| program))),
        }
    }

    fn name(&self) -> impl fmt::Display {
        fmt::from_fn(|formatter| match &self.target {
            BreakpointTarget::Source((Position { place, line, column: None }, _)) => write!(formatter, "{place}:{line}"),
            BreakpointTarget::Source((Position { place, line, column: Some(column) }, _)) => write!(formatter, "{place}:{line}:{column}"),
            BreakpointTarget::Function { function: name } | BreakpointTarget::Data((Watchpoint { watch: name, .. }, _)) => formatter.write_str(name),
        })
    }

    fn owned_by(&self, index: usize) -> bool { self.target.try_as_data_ref().and_then(|(_, binding)| binding.as_ref()).is_none_or(|&(program, _)| program == index) }

    fn position(&self) -> Option<&Position> { self.target.try_as_source_ref().map(|(at, _)| at) }

    fn log(&self) -> Option<&String> { self.target.try_as_source_ref()?.1.log.as_ref() }

    fn supported(&self, debuggee: &Debuggee) -> Result<(), Fault> {
        match &self.target {
            BreakpointTarget::Function { .. } => require!(debuggee, supports_function_breakpoints),
            BreakpointTarget::Data(_) => require!(debuggee, supports_data_breakpoints),
            BreakpointTarget::Source((_, source)) => require!(debuggee, supports_log_points, source.log.is_some()),
        }?;
        require!(debuggee, supports_conditional_breakpoints, self.condition.is_some())?;
        require!(debuggee, supports_hit_conditional_breakpoints, self.hit.is_some())
    }
}

// --- [BINDINGS]

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, derive_more::Display)]
#[display(rename_all = "lowercase")]
enum BindingState {
    Failed,
    Pending,
    Bound,
}

#[derive(Debug, Clone)]
struct Binding {
    state: BindingState,
    id: Option<u64> = None,
    line: Option<u64> = None,
    message: Option<String>,
}

impl From<dap_types::Breakpoint> for Binding {
    fn from(dap_types::Breakpoint { id, verified, message, line, reason, .. }: dap_types::Breakpoint) -> Self {
        let state = match (verified, reason) {
            (true, _) => BindingState::Bound,
            (false, Some(BreakpointReason::Failed)) => BindingState::Failed,
            (false, Some(BreakpointReason::Pending) | None) => BindingState::Pending,
        };
        Self { state, id, line, message }
    }
}

#[derive(Debug)]
pub(super) struct Breakpoint {
    definition: Arc<Definition>,
    stops: u64 = 0,
    bindings: BTreeMap<usize, Binding> = BTreeMap::new(),
}

impl Breakpoint {
    fn hit_by(&self, index: usize, ids: &[i64]) -> bool { self.bindings.get(&index).and_then(|placed| placed.id).is_some_and(|id| ids.contains(&id.cast_signed())) }

    pub(super) fn reported(&self, lead: Option<&Stop>, exited: bool) -> Option<Row> {
        match lead {
            Some(stop) => (stop.originating_thread_stopped() && self.hit_by(stop.program, stop.event.hit_breakpoint_ids.as_deref()?)).then(|| self.row(None)),
            None if exited && self.stops == 0 => match self.state().0 {
                BindingState::Bound => self.definition.log().is_none().then(|| self.row(Some("unhit"))),
                BindingState::Failed | BindingState::Pending => Some(self.row(Some("unbound"))),
            },
            None => None,
        }
    }

    fn row(&self, outcome: Option<&str>) -> Row {
        let (kind, watched) = match &self.definition.target {
            BreakpointTarget::Source(_) => (outcome.is_none().then_some("breakpoint"), [None, None]),
            BreakpointTarget::Function { .. } => (Some("function"), [None, None]),
            BreakpointTarget::Data((Watchpoint { reference, access, .. }, _)) => (Some("data"), [Some(format!("ref {reference}")), access.as_ref().map(wire_name)]),
        };
        let stopped = match self.stops {
            0 => None,
            1 => Some("stopped 1 time".to_owned()),
            stops => Some(format!("stopped {stops} times")),
        };
        let (state, moved, message) = self.state();
        let Definition { condition, hit, .. } = self.definition.as_ref();
        let [condition, hit, log] = [("if", condition.as_ref()), ("hit", hit.as_ref()), ("log", self.definition.log())].map(|(term, held)| held.map(|held| format!("{term} {held}")));
        let facts = iter::chain([moved.map(|line| format!("moved to line {line}")), stopped, message.map(str::to_owned)], watched).chain([condition, hit, log]);
        Row::new(iter::chain(outcome, kind).map(Either::Left).chain([Either::Right(self.definition.name())])).value(state).facts(facts.flatten())
    }

    fn state(&self) -> (BindingState, Option<u64>, Option<&str>) {
        let best = self.bindings.values().max_by_key(|binding| binding.state);
        let state = match self.stops {
            0 => best.map_or(BindingState::Pending, |held| held.state),
            _ => BindingState::Bound,
        };
        let moved = best.and_then(|held| held.line).filter(|&bound| state == BindingState::Bound && self.definition.position().is_some_and(|at| at.line != bound));
        (state, moved, best.filter(|held| held.state == state).and_then(|held| held.message.as_deref()))
    }
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
enum Group {
    Source(Arc<SourcePath>),
    Function,
    Data,
}

#[derive(Clone, Copy)]
pub(super) enum BindingUpdate<'point> {
    Reconcile,
    Clear,
    At(&'point Definition),
}

#[derive(Debug, Default)]
struct Deployment {
    acknowledged: bool,
    points: Vec<Arc<Definition>>,
}

#[derive(Debug, Default)]
struct ProgramBindings {
    groups: BTreeMap<Group, Deployment>,
    exceptions: ExceptionBindings,
    changing: Option<HashMap<u64, Option<Binding>>>,
}

impl ProgramBindings {
    fn answers<K>(&mut self, keys: impl IntoIterator<Item = K>, replies: Vec<dap_types::Breakpoint>) -> impl Iterator<Item = (K, Binding)> {
        let changes = self.changing.take().unwrap_or_default();
        iter::zip(keys, replies).filter_map(move |(key, bound)| {
            let latest = bound.id.and_then(|id| changes.get(&id)).cloned().unwrap_or_else(|| Some(Binding::from(bound)));
            latest.map(|binding| (key, binding))
        })
    }
}

#[derive(Debug)]
pub(crate) struct Registry {
    pub(super) requested: Vec<Breakpoint>,
    pub(super) exceptions: Option<Vec<ExceptionFilter>> = None,

    until: BTreeMap<usize, Vec<(Breakpoint, usize)>> = BTreeMap::new(),
    programs: BTreeMap<usize, ProgramBindings> = BTreeMap::new(),
}

impl Registry {
    pub(super) async fn of(language: Language, specs: Vec<BreakpointSpec>, exceptions: Option<Vec<ExceptionFilter>>) -> Result<Self, DerangError> {
        let read = stream::iter(specs).then(async |spec| Definition::of(language, spec).await.map(|definition| Breakpoint { definition: Arc::new(definition), .. }));
        Ok(Self { requested: read.try_collect().await?, exceptions, .. })
    }

    pub(crate) fn restart(&self, start: &Start<Target>) -> (Start<Target, Option<Language>>, Restart) {
        let ((breakpoints, points), dropped) = self.requested.iter().partition_map(|point| {
            let held = &point.definition;
            let keep = |target| {
                let spec = BreakpointSpec { target, condition: held.condition.clone(), hit: held.hit.clone() };
                let (state, moved, _) = point.state();
                Either::Left((spec, (held.clone(), state, moved)))
            };
            match &held.target {
                BreakpointTarget::Source((_, source)) => keep(BreakpointTarget::Source(source.clone())),
                BreakpointTarget::Function { function } => keep(BreakpointTarget::Function { function: function.clone() }),
                BreakpointTarget::Data(_) => Either::Right(held.clone()),
            }
        });
        (Start { language: Some(start.language), breakpoints, exceptions: self.exceptions.clone(), ..start.clone() }, Restart { points, dropped })
    }

    pub(super) fn places(&self) -> impl Iterator<Item = &SourcePath> { self.requested.iter().filter_map(|held| held.definition.position()).map(|at| at.place.as_ref()).unique() }

    pub(super) fn admits(&self, debuggee: &Debuggee, index: usize) -> Result<(), DerangError> {
        self.requested.iter().filter(|point| point.definition.owned_by(index)).try_for_each(|point| point.definition.supported(debuggee))?;
        exceptions::admit(debuggee, self.exceptions.as_deref().unwrap_or_default())?;
        Ok(())
    }

    fn replace(&mut self, mut additions: Self, removals: &[Definition], active: usize) -> Result<(), Fault> {
        let recoverable = self.programs.values().flat_map(|program| program.groups.values()).filter(|group| !group.acknowledged).flat_map(|group| group.points.iter().map(Arc::as_ref));
        let requested = self.requested.iter().map(|point| point.definition.as_ref());
        let known = iter::chain(requested, recoverable).map(|point| point.identity(active)).collect::<HashSet<_>>();
        let missing = removals.iter().find(|point| !known.contains(&point.identity(active)));
        missing.map_or(Ok(()), |point| Err(Fault::Absent { given: point.name().to_string(), held: self.requested.iter().map(|held| held.definition.name().to_string()).collect() }))?;
        let added = additions.requested.iter().map(|point| point.definition.as_ref());
        let replacing = iter::chain(added, removals).map(|point| point.identity(active)).collect::<HashSet<_>>();
        self.requested.retain(|point| !replacing.contains(&point.definition.identity(active)));
        self.requested.append(&mut additions.requested);
        self.exceptions = additions.exceptions.or_else(|| self.exceptions.take());
        Ok(())
    }

    fn lease(&mut self, index: usize, asked: Arc<Definition>) -> Arc<Definition> {
        let position = asked.position();
        let waiting = self.until.entry(index).or_default();
        match waiting.iter_mut().find(|(point, _)| point.definition.position() == position) {
            Some((point, waiters)) => {
                *waiters = waiters.strict_add(1);
                point.definition.clone()
            }
            None => {
                let plain = self.requested.iter().filter(|point| {
                    let definition = &point.definition;
                    definition.position() == position && definition.condition.is_none() && definition.hit.is_none() && definition.log().is_none()
                });
                let bound = plain.filter_map(|point| point.bindings.get(&index).map(|binding| (&point.definition, binding))).find(|(_, binding)| binding.state != BindingState::Failed);
                let (definition, bindings) = bound.map_or((asked, BTreeMap::new()), |(definition, binding)| (definition.clone(), BTreeMap::from([(index, binding.clone())])));
                waiting.push((Breakpoint { definition: definition.clone(), bindings, .. }, 1));
                definition
            }
        }
    }

    pub(super) fn changed(&mut self, index: usize, BreakpointEvent { reason, breakpoint }: BreakpointEvent) {
        let id = breakpoint.id;
        let replacement = (reason != BreakpointEventReason::Removed).then(|| Binding::from(breakpoint));
        let remove = |binding: &mut Binding| match &replacement {
            _ if id.is_none() || binding.id != id => false,
            Some(value) => {
                binding.clone_from(value);
                false
            }
            None => true,
        };
        let until = self.until.get_mut(&index).into_iter().flatten().map(|(point, _)| point);
        iter::chain(&mut self.requested, until).for_each(|held| {
            held.bindings.get_mut(&index).is_some_and(remove).then(|| held.bindings.remove(&index));
        });
        self.programs.get_mut(&index).into_iter().for_each(|program| {
            program.exceptions.caught.retain(|_, binding| !remove(binding));
            program.changing.as_mut().zip(id).into_iter().for_each(|(changes, id)| drop(changes.insert(id, replacement.clone())));
        });
    }

    pub(super) fn hit(&mut self, index: usize, ids: &[i64]) -> Option<Cause> {
        let reached = self.until.get(&index).is_some_and(|until| until.iter().any(|(held, _)| held.hit_by(index, ids)));
        let stopped = self.requested.iter_mut().filter(|held| held.hit_by(index, ids)).update(|held| held.stops = held.stops.strict_add(1)).count();
        reached.then_some(Cause::Until).or((stopped > 0).then_some(Cause::Breakpoint))
    }

    fn plan(&self, index: usize, update: BindingUpdate<'_>) -> impl Iterator<Item = (Group, Vec<Arc<Definition>>)> {
        let target = match update {
            BindingUpdate::At(point) => Some(point.group()),
            BindingUpdate::Reconcile | BindingUpdate::Clear => None,
        };
        let selected = move |group: &Group| target.as_ref().is_none_or(|wanted| group == wanted);
        let mut desired = BTreeMap::<_, Vec<_>>::new();
        (!matches!(update, BindingUpdate::Clear)).then(|| self.bound_by(index)).into_iter().flatten().for_each(|point| {
            let group = point.definition.group();
            selected(&group).then(|| desired.entry(group).or_default().push(point.definition.clone()));
        });
        let deployed = self.programs.get(&index).into_iter().flat_map(|program| &program.groups).filter(move |(group, _)| selected(group));
        desired.into_iter().merge_join_by(deployed, |(group, _), (sent, _)| group.cmp(sent)).filter_map(|group| match group {
            EitherOrBoth::Both((_, wanted), (_, sent)) if sent.acknowledged && sent.points.iter().eq_by(&wanted, Arc::ptr_eq) => None,
            EitherOrBoth::Left(request) | EitherOrBoth::Both(request, _) => Some(request),
            EitherOrBoth::Right((group, _)) => Some((group.clone(), Vec::new())),
        })
    }

    fn bound_by(&self, index: usize) -> impl Iterator<Item = &Breakpoint> {
        let until = self.until.get(&index).map_or_default(Vec::as_slice);
        let requested = self.requested.iter();
        let active = match until {
            [] => Either::Left(requested),
            [_, ..] => {
                let temporary = || until.iter().map(|(point, _)| point);
                let positions = temporary().filter_map(|point| point.definition.position().map(|at| (at, point))).collect::<HashMap<_, _>>();
                let requested = requested.map(move |point| point.definition.position().and_then(|at| positions.get(at).copied()).unwrap_or(point));
                Either::Right(requested.chain(temporary()).unique_by(|point| Arc::as_ptr(&point.definition)))
            }
        };
        active.filter(move |own| own.definition.owned_by(index))
    }
}

#[derive(Debug)]
pub(crate) struct Restart {
    points: Vec<(Arc<Definition>, BindingState, Option<u64>)>,
    dropped: Vec<Arc<Definition>>,
}

impl Restart {
    pub(crate) fn changes(&self, current: &Registry) -> Vec<Row> {
        let changed = iter::zip(&self.points, &current.requested).filter_map(|((was, state, line), now)| {
            let (bound, at, _) = now.state();
            let moved = was.position() != now.definition.position();
            (moved || (*state, *line) != (bound, at)).then(|| now.row(None).facts(moved.then(|| format!("was {}", was.name()))))
        });
        changed.chain(self.dropped.iter().map(|own| Row::new([format_args!("data {}", own.name())]).value("dropped with its process"))).collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECONCILIATION]

pub(crate) async fn edit(session: &Arc<Core>, Edit { add, remove, exceptions, .. }: Edit) -> Result<Vec<Row>, DerangError> {
    let selection = inspection::current(session, None, Demand::Recorded)?;
    let Selection { debuggee, index: active, .. } = &selection;
    let mut asked = Registry::of(session.start.language, add, exceptions).await?;
    asked.admits(debuggee, *active)?;
    let watched = asked.requested.iter_mut().filter_map(|point| Arc::make_mut(&mut point.definition).target.try_as_data_mut());
    stream::iter(watched)
        .map(Ok)
        .try_for_each(async |(Watchpoint { watch, reference, .. }, data)| {
            let reference = selection.container(session, *reference)?.reference;
            let resolving = DataBreakpointInfoArguments { variables_reference: Some(reference), name: watch.clone(), frame_id: None, bytes: None, as_address: None, mode: None };
            let info = debuggee.connection.request::<requests::DataBreakpointInfo>(resolving).await?;
            *data = Some((*active, info.data_id.ok_or_else(|| Fault::Unwatchable { watch: watch.clone(), reason: info.description })?));
            Ok::<_, DerangError>(())
        })
        .await?;

    let targets = stream::iter(remove).then(|target| Definition::of(session.start.language, BreakpointSpec { target, condition: None, hit: None }));
    let removed = targets.try_collect::<Vec<_>>().await?;

    let replaces = !asked.requested.is_empty() || !removed.is_empty() || asked.exceptions.is_some();
    let updates = replaces
        .then(|| session.state.send_modify(|held| publish(held, session.first_program(), &selection, asked, &removed)))
        .transpose()?
        .map(|programs| reconcile_programs(session, *active, programs));
    OptionFuture::from(updates).await.transpose()?;

    Ok(session.read(|held| {
        let registry = &held.registry;
        let filters = registry.programs.get(active).map(|program| &program.exceptions);
        let stated = exceptions::effective(session, debuggee, registry.exceptions.as_deref());
        let unset = registry.requested.is_empty().then(|| Row::new(["breakpoints"]).value("none"));
        registry.requested.iter().map(|point| point.row(None)).chain(unset).chain(exceptions::rows(debuggee, &stated, filters)).collect()
    }))
}

fn publish(state: &mut State, first: usize, selected: &Selection, additions: Registry, removals: &[Definition]) -> Result<Range<usize>, DerangError> {
    let Selection { index: active, debuggee, .. } = selected;
    let programs = state.debuggees.iter().enumerate().skip(first);
    programs.filter(|&(index, own)| index != *active && own.accepts_breakpoints()).try_for_each(|(index, own)| additions.admits(own, index))?;
    let stopped = state.phase.focus(Some(*active)).is_some() && state.debuggees.get(*active).is_some_and(|now| now.revision == debuggee.revision);
    let watches = (!stopped).then(|| additions.requested.iter().find_map(|point| point.definition.target.try_as_data_ref())).flatten();
    watches.map_or(Ok(()), |(data, _)| Err(Fault::Unwatched { watch: data.watch.clone() }))?;
    state.registry.replace(additions, removals, *active)?;
    Ok(first..state.debuggees.len())
}

async fn reconcile_programs(session: &Arc<Core>, active: usize, programs: Range<usize>) -> Result<(), DerangError> {
    let launch = |index| {
        let owner = session.clone();
        session.tracker.spawn(async move {
            let result = apply(&owner, index, BindingUpdate::Reconcile).await;
            result.as_ref().err().filter(|_| index != active).into_iter().for_each(|error| owner.note(format_args!("program {index} breakpoint update failed: {}", Report::new(error))));
            result
        })
    };
    programs.filter(|&index| index != active).map(&launch).for_each(drop);
    launch(active).await.map_err(io::Error::other)?
}

// --- [DEPLOYMENT]

pub(super) async fn apply(session: &Core, index: usize, update: BindingUpdate<'_>) -> Result<(), DerangError> {
    let clearing = matches!(update, BindingUpdate::Clear);
    let edits = session.debuggee(index, |own| own.edits.clone())?;
    let _ordered = edits.lock().await;
    let debuggee = session.debuggee(index, Arc::clone)?;
    let ready = index >= session.first_program() && debuggee.accepts_breakpoints();
    let planned = session.read(|held| {
        (ready && (clearing || !held.phase.ended())).then(|| {
            let registry = &held.registry;
            let declared = debuggee.capabilities.exception_breakpoint_filters.as_ref().is_some_and(|filters| !filters.is_empty());
            let filters = match update {
                _ if !declared => None,
                BindingUpdate::At(_) => None,
                BindingUpdate::Clear => Some(Cow::Borrowed(&[][..])),
                BindingUpdate::Reconcile => Some(exceptions::effective(session, &debuggee, registry.exceptions.as_deref())),
            };
            let previous = registry.programs.get(&index).and_then(|program| program.exceptions.sent.as_deref());
            (registry.plan(index, update).collect_vec(), filters.filter(|wanted| Some(wanted.as_ref()) != previous).map(Cow::into_owned))
        })
    });
    let clear = |()| session.state.held.with_mut(|held| held.registry.programs.get_mut(&index).into_iter().for_each(|program| program.changing = None));
    let sending = async |(groups, exception_update): (Vec<_>, Option<_>)| {
        let _pending = DropGuard::new((), clear);
        let placed = stream::iter(groups).then(async |(group, points)| place(session, index, &debuggee, group, points).await);
        let caught = stream::iter(exception_update).then(async |wanted| exceptions::apply(session, index, &debuggee, wanted).await);
        let errors = placed.chain(caught).filter_map(async |result| result.err()).collect::<Vec<_>>().await;
        match <[_; 1]>::try_from(errors) {
            Ok([error]) => Err(error),
            Err(errors) => NEVec::try_from_vec(errors).map_or(Ok(()), |errors| Err(Fault::BreakpointUpdates { errors }.into())),
        }
    };
    OptionFuture::from(planned.map(sending)).await.unwrap_or(Ok(()))
}

async fn place(session: &Core, index: usize, debuggee: &Debuggee, group: Group, sent: Vec<Arc<Definition>>) -> Result<(), DerangError> {
    session.state.send_modify(|held| {
        let program = held.registry.programs.entry(index).or_default();
        program.changing = Some(HashMap::new());
        let deployed = program.groups.entry(group.clone()).or_default();
        deployed.acknowledged = false;
        sent.iter().for_each(|point| {
            (!deployed.points.iter().any(|known| Arc::ptr_eq(known, point))).then(|| deployed.points.push(point.clone()));
        });
    });

    let connection = &debuggee.connection;
    let placed = match &group {
        Group::Source(source) => {
            let breakpoints = sent.iter().filter_map(|own| {
                let (at, original) = own.target.try_as_source_ref()?;
                Some(SourceBreakpoint { line: at.line, column: at.column, condition: own.condition.clone(), hit_condition: own.hit.clone(), log_message: original.log.clone(), mode: None })
            });
            let asked = SetBreakpointsArguments { source: source.source(), breakpoints: Some(breakpoints.collect()), lines: None, source_modified: Some(false) };
            connection.request::<requests::SetBreakpoints>(asked).await?.breakpoints
        }
        Group::Function => {
            let breakpoints = sent.iter().filter_map(|own| match &own.target {
                BreakpointTarget::Function { function } => Some(FunctionBreakpoint { name: function.clone(), condition: own.condition.clone(), hit_condition: own.hit.clone() }),
                BreakpointTarget::Source(_) | BreakpointTarget::Data(_) => None,
            });
            connection.request::<requests::SetFunctionBreakpoints>(SetFunctionBreakpointsArguments { breakpoints: breakpoints.collect() }).await?.breakpoints
        }
        Group::Data => {
            let watchpoints = sent.iter().filter_map(|own| {
                let (point, binding) = own.target.try_as_data_ref()?;
                Some(
                    binding
                        .as_ref()
                        .map(|(_, data_id)| DataBreakpoint { data_id: data_id.clone(), access_type: point.access, condition: own.condition.clone(), hit_condition: own.hit.clone() })
                        .ok_or_else(|| Fault::Unwatched { watch: point.watch.clone() }),
                )
            });
            connection.request::<requests::SetDataBreakpoints>(SetDataBreakpointsArguments { breakpoints: watchpoints.collect::<Result<_, _>>()? }).await?.breakpoints
        }
    };

    session.state.send_modify(|held| {
        let Registry { requested, until, programs, .. } = &mut held.registry;
        let program = programs.entry(index).or_default();
        let bindings = program.answers(sent.iter().map(Arc::as_ptr), placed).collect::<HashMap<_, _>>();
        let temporary = until.get_mut(&index).into_iter().flatten().map(|(point, _)| point);
        let points = iter::chain(requested, temporary).filter(|own| own.definition.group() == group && own.definition.owned_by(index));
        points.for_each(|own| match bindings.get(&Arc::as_ptr(&own.definition)) {
            Some(answer) => drop(own.bindings.insert(index, answer.clone())),
            None => drop(own.bindings.remove(&index)),
        });
        let deployed = &mut program.groups;
        match &sent {
            deref!([]) => drop(deployed.remove(&group)),
            _ => drop(deployed.insert(group, Deployment { acknowledged: true, points: sent })),
        }
    });
    Ok(())
}

// --- [RUN_UNTIL]

pub(super) async fn until(session: &Arc<Core>, index: usize, Location { file, line }: &Location) -> Result<DropGuard<Arc<Definition>, impl FnOnce(Arc<Definition>)>, DerangError> {
    let target = BreakpointTarget::Source(BreakpointSource { file: file.clone(), log: None, location: SourceLocation::Number { line: *line, column: None } });
    let asked = Arc::new(Definition::of(session.start.language, BreakpointSpec { target, condition: None, hit: None }).await?);
    let armed = session.state.send_modify(|held| held.registry.lease(index, asked));
    let owner = session.clone();
    let guard = DropGuard::new(armed, move |left| {
        drop(session.tracker.spawn(async move { forget(&owner, index, &left).await.unwrap_or_else(|error| owner.note(format_args!("run-until breakpoint unremoved: {}", Report::new(error)))) }));
    });
    apply(session, index, BindingUpdate::At(&guard)).await?;
    let failed = session.read(|held| {
        let candidate = held.registry.until.get(&index).into_iter().flatten().find(|(point, _)| Arc::ptr_eq(&point.definition, &guard));
        let binding = candidate.and_then(|(point, _)| point.bindings.get(&index));
        binding.is_none_or(|bound| bound.state == BindingState::Failed).then(|| binding.and_then(|bound| bound.message.clone()).unwrap_or_else(|| format!("cannot bind {file}:{line}")))
    });
    match failed {
        Some(detail) => {
            let refused = Fault::Refused { command: requests::SetBreakpoints::COMMAND, message: None, detail: Some(detail) }.into();
            let cleanup = forget(session, index, &DropGuard::dismiss(guard)).await;
            Err(match cleanup {
                Ok(()) => refused,
                Err(error) => Fault::BreakpointUpdates { errors: NEVec::from((refused, vec![error])) }.into(),
            })
        }
        None => Ok(guard),
    }
}

pub(super) async fn forget(session: &Arc<Core>, index: usize, armed: &Arc<Definition>) -> Result<(), DerangError> {
    let released = |(point, waiters): &mut (Breakpoint, usize)| {
        Arc::ptr_eq(&point.definition, armed) && {
            *waiters = waiters.strict_sub(1);
            *waiters == 0
        }
    };
    let removed = session.state.send_if_modified(|held| {
        let waiting = &mut held.registry.until;
        let removed = waiting.get_mut(&index).is_some_and(|points| points.extract_if(.., released).next().is_some());
        waiting.get(&index).is_some_and(Vec::is_empty).then(|| waiting.remove(&index));
        removed
    });
    let repair = removed.then(|| {
        let (owner, point) = (session.clone(), armed.clone());
        session.tracker.spawn(async move { apply(&owner, index, BindingUpdate::At(&point)).await })
    });
    OptionFuture::from(repair).await.transpose().map_err(io::Error::other)?.transpose().map(drop)
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use self::exceptions::ExceptionFilter;
