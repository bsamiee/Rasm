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
use crate::errors::{DerangError, Fault};

// --- [MODULES] -------------------------------------------------------------------------

mod exceptions;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SPECIFICATIONS]

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, JsonSchema)]
pub(crate) struct BreakpointSource {
    #[schemars(description = "Absolute source path, or a source a frame or sources row names by URL or angle-bracket name (<string>, <node_internals>/main.js), which takes line alone")]
    pub(crate) file: String,
    #[schemars(description = "Logpoint: print this message, {expression} interpolated, in place of stopping")]
    pub(crate) log: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum BreakpointTarget {
    Number {
        #[serde(flatten)]
        source: BreakpointSource,
        line: u32,
        #[schemars(description = "Column of one function or lambda among several on the line, for JavaScript and C#; native and Python lambdas stop by line alone")]
        column: Option<u32>,
    },
    Statement {
        #[serde(flatten)]
        source: BreakpointSource,
        #[schemars(description = "Text of the line to stop on, or a distinctive part of it, matched against the file as it is now")]
        statement: String,
        #[schemars(description = "Occurrence of statement nearest this line wins when the text occurs more than once")]
        near: Option<u32>,
    },
    Function {
        #[schemars(description = "Function to stop on entering, named as the adapter resolves it")]
        function: String,
    },
    Data {
        #[schemars(description = "Variable whose memory to watch from a stop (breakpoints.add only); stops the program on access")]
        watch: String,
        #[schemars(description = "Ref of the scope or structured value holding watch")]
        reference: u64,
        #[schemars(description = "Access that stops the program; the adapter's default when absent")]
        access: Option<DataBreakpointAccessType>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, JsonSchema)]
pub(crate) struct BreakpointSpec {
    #[serde(flatten)]
    pub(crate) target: BreakpointTarget,
    #[schemars(description = "Stop only when this expression is true")]
    pub(crate) condition: Option<String>,
    #[schemars(description = "Stop on this hit count in the adapter's own syntax: an expression such as >=5 or %2 for debugpy, js-debug, and CodeLLDB, a count for lldb-dap and DNCDbg")]
    pub(crate) hit: Option<String>,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub(crate) struct Edit {
    pub(crate) session: SessionId,
    #[serde(default)]
    pub(crate) add: Vec<BreakpointSpec>,
    #[serde(default)]
    #[schemars(description = "Targets to remove, using file and line or statement, function, or watch with reference and access")]
    pub(crate) remove: Vec<BreakpointTarget>,
    #[schemars(description = "Replaces the armed exception filters")]
    pub(crate) exceptions: Option<Vec<ExceptionFilter>>,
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

#[derive(Debug, Clone, strum::EnumTryAs)]
enum Resolution {
    Source(Position),
    Function,
    Data(Option<(usize, String)>),
}

#[derive(Debug, Clone)]
pub(super) struct Definition {
    spec: BreakpointSpec,
    resolution: Resolution,
}

impl Definition {
    async fn of(language: Language, spec: BreakpointSpec) -> Result<Self, DerangError> {
        let source_at = |place, line, column: Option<u32>| Resolution::Source(Position { place: Arc::new(place), line: u64::from(line), column: column.map(u64::from) });
        let resolution = match &spec.target {
            BreakpointTarget::Number { source, line, column } => source_at(SourcePath::of(language, &source.file)?, *line, *column),
            BreakpointTarget::Statement { source, statement, near } => {
                let path = match SourcePath::of(language, &source.file)? {
                    SourcePath::File(path) => Ok(path),
                    SourcePath::Virtual(_) => Err(Fault::Named { name: source.file.clone() }),
                }?;
                let (text, wanted) = (fs_err::tokio::read_to_string(&path).await?, statement.trim());
                let holding = iter::zip(1_u32.., text.lines().map(str::trim)).filter(|(_, line)| line.contains(wanted));
                let lines = holding.max_set_by_key(|(_, line)| *line == wanted).into_iter().map(|(number, _)| number).collect_vec();
                let nearest = lines.iter().copied().min_by_key(|line| near.map(|near| line.abs_diff(near))).filter(|_| near.is_some() || lines.len() == 1);
                let line = nearest.ok_or_else(|| Fault::Statement { statement: wanted.to_owned(), file: path.clone(), lines })?;
                source_at(SourcePath::File(path), line, None)
            }
            BreakpointTarget::Function { .. } => Resolution::Function,
            BreakpointTarget::Data { .. } => Resolution::Data(None),
        };
        Ok(Self { spec, resolution })
    }

    fn group(&self) -> Group {
        match &self.resolution {
            Resolution::Source(at) => Group::Source(at.place.clone()),
            Resolution::Function => Group::Function,
            Resolution::Data(_) => Group::Data,
        }
    }

    fn identity(&self, active: usize) -> Either<&Position, (&BreakpointTarget, usize)> {
        let program = self.resolution.try_as_data_ref().and_then(Option::as_ref).map_or(active, |&(program, _)| program);
        self.resolution.try_as_source_ref().map_or(Either::Right((&self.spec.target, program)), Either::Left)
    }

    fn name(&self) -> impl fmt::Display {
        fmt::from_fn(|formatter| match (self.resolution.try_as_source_ref(), &self.spec.target) {
            (Some(Position { place, line, column: None }), _) => write!(formatter, "{place}:{line}"),
            (Some(Position { place, line, column: Some(column) }), _) => write!(formatter, "{place}:{line}:{column}"),
            (
                None,
                BreakpointTarget::Number { source: BreakpointSource { file: name, .. }, .. }
                | BreakpointTarget::Statement { source: BreakpointSource { file: name, .. }, .. }
                | BreakpointTarget::Function { function: name }
                | BreakpointTarget::Data { watch: name, .. },
            ) => formatter.write_str(name),
        })
    }

    fn owned_by(&self, index: usize) -> bool { self.resolution.try_as_data_ref().and_then(Option::as_ref).is_none_or(|&(program, _)| program == index) }

    fn supported(&self, debuggee: &Debuggee) -> Result<(), Fault> {
        match self.spec.target {
            BreakpointTarget::Function { .. } => require!(debuggee, supports_function_breakpoints),
            BreakpointTarget::Data { .. } => require!(debuggee, supports_data_breakpoints),
            BreakpointTarget::Number { .. } | BreakpointTarget::Statement { .. } => require!(debuggee, supports_log_points, self.log().is_some()),
        }?;
        require!(debuggee, supports_conditional_breakpoints, self.spec.condition.is_some())?;
        require!(debuggee, supports_hit_conditional_breakpoints, self.spec.hit.is_some())
    }

    const fn log(&self) -> Option<&String> {
        match &self.spec.target {
            BreakpointTarget::Number { source, .. } | BreakpointTarget::Statement { source, .. } => source.log.as_ref(),
            BreakpointTarget::Function { .. } | BreakpointTarget::Data { .. } => None,
        }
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
        let (kind, watched) = match &self.definition.spec.target {
            BreakpointTarget::Number { .. } | BreakpointTarget::Statement { .. } => (outcome.is_none().then_some("breakpoint"), [None, None]),
            BreakpointTarget::Function { .. } => (Some("function"), [None, None]),
            BreakpointTarget::Data { reference, access, .. } => (Some("data"), [Some(format!("ref {reference}")), access.as_ref().map(wire_name)]),
        };
        let stopped = match self.stops {
            0 => None,
            1 => Some("stopped 1 time".to_owned()),
            stops => Some(format!("stopped {stops} times")),
        };
        let (state, moved) = self.state();
        let message = self.best_binding().filter(|held| held.state == state).and_then(|held| held.message.clone());
        let BreakpointSpec { condition, hit, .. } = &self.definition.spec;
        let [condition, hit, log] = [("if", condition.as_ref()), ("hit", hit.as_ref()), ("log", self.definition.log())].map(|(term, held)| held.map(|held| format!("{term} {held}")));
        let facts = iter::chain([moved.map(|line| format!("moved to line {line}")), stopped, message], watched).chain([condition, hit, log]);
        Row::new(iter::chain(outcome, kind).map(Either::Left).chain([Either::Right(self.definition.name())])).value(state).facts(facts.flatten())
    }

    fn state(&self) -> (BindingState, Option<u64>) {
        let best = self.best_binding();
        let state = match self.stops {
            0 => best.map_or(BindingState::Pending, |held| held.state),
            _ => BindingState::Bound,
        };
        let moved = best.and_then(|held| held.line).filter(|&bound| state == BindingState::Bound && self.definition.resolution.try_as_source_ref().is_some_and(|at| at.line != bound));
        (state, moved)
    }

    fn best_binding(&self) -> Option<&Binding> { self.bindings.values().max_by_key(|binding| binding.state) }
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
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

#[derive(Debug)]
pub(crate) struct Registry {
    pub(super) requested: Vec<Breakpoint>,
    pub(super) exceptions: Option<Vec<ExceptionFilter>> = None,

    until: BTreeMap<usize, Vec<(Breakpoint, usize)>> = BTreeMap::new(),
    programs: BTreeMap<usize, ProgramBindings> = BTreeMap::new(),
}

impl Registry {
    pub(crate) async fn of(language: Language, specs: Vec<BreakpointSpec>, exceptions: Option<Vec<ExceptionFilter>>) -> Result<Self, DerangError> {
        let read = stream::iter(specs).then(async |spec| Definition::of(language, spec).await.map(|definition| Breakpoint { definition: Arc::new(definition), .. }));
        Ok(Self { requested: read.try_collect().await?, exceptions, .. })
    }

    pub(crate) fn restart(&self) -> Restart {
        let points = self.requested.iter().map(|point| (point.definition.clone(), point.state())).collect();
        Restart { points, exceptions: self.exceptions.clone() }
    }

    pub(super) fn places(&self) -> impl Iterator<Item = &SourcePath> { self.requested.iter().filter_map(|held| held.definition.resolution.try_as_source_ref()).map(|at| at.place.as_ref()).unique() }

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
        let position = asked.resolution.try_as_source_ref();
        let waiting = self.until.entry(index).or_default();
        match waiting.iter_mut().find(|(point, _)| point.definition.resolution.try_as_source_ref() == position) {
            Some((point, waiters)) => {
                *waiters = waiters.strict_add(1);
                point.definition.clone()
            }
            None => {
                let plain = self.requested.iter().filter(|point| {
                    let definition = &point.definition;
                    definition.resolution.try_as_source_ref() == position && definition.spec.condition.is_none() && definition.spec.hit.is_none() && definition.log().is_none()
                });
                let bound = plain.filter_map(|point| point.bindings.get(&index).map(|binding| (&point.definition, binding))).find(|(_, binding)| binding.state != BindingState::Failed);
                let (definition, bindings) = bound.map_or((asked, BTreeMap::new()), |(definition, binding)| (definition.clone(), BTreeMap::from([(index, binding.clone())])));
                waiting.push((Breakpoint { definition: definition.clone(), bindings, .. }, 1));
                definition
            }
        }
    }

    pub(super) fn changed(&mut self, index: usize, event: &BreakpointEvent) {
        let named = |binding: &Binding| event.breakpoint.id.is_some_and(|id| binding.id == Some(id));
        let replacement = (event.reason != BreakpointEventReason::Removed).then(|| Binding::from(event.breakpoint.clone()));
        let until = self.until.get_mut(&index).into_iter().flatten().map(|(point, _)| point);
        let placed = iter::chain(&mut self.requested, until).filter(|held| held.bindings.get(&index).is_some_and(named));
        placed.for_each(|held| {
            held.bindings.remove(&index);
            held.bindings.extend(replacement.clone().map(|value| (index, value)));
        });
        let keep = |_: &String, binding: &mut Binding| match replacement.as_ref().filter(|_| named(binding)) {
            Some(value) => {
                binding.clone_from(value);
                true
            }
            None => !named(binding),
        };
        self.programs.get_mut(&index).into_iter().for_each(|program| {
            program.exceptions.caught.retain(keep);
            program.changing.iter_mut().for_each(|changes| changes.extend(event.breakpoint.id.map(|id| (id, replacement.clone()))));
        });
    }

    pub(super) fn hit(&mut self, index: usize, ids: &[i64]) -> Option<Cause> {
        let reached = self.until.get(&index).is_some_and(|until| until.iter().any(|(held, _)| held.hit_by(index, ids)));
        let stopped = self.requested.iter_mut().filter(|held| held.hit_by(index, ids)).update(|held| held.stops = held.stops.strict_add(1)).count();
        iter::chain(reached.then_some(Cause::Until), (stopped > 0).then_some(Cause::Breakpoint)).max()
    }

    fn plan(&self, index: usize, update: BindingUpdate<'_>) -> impl Iterator<Item = (Group, Vec<Arc<Definition>>)> {
        let target = match update {
            BindingUpdate::At(point) => Some(point.group()),
            BindingUpdate::Reconcile | BindingUpdate::Clear => None,
        };
        let selected = move |group: &Group| target.as_ref().is_none_or(|wanted| group == wanted);
        let mut desired = BTreeMap::<_, Vec<_>>::new();
        self.bound_by(index).filter(|_| !matches!(update, BindingUpdate::Clear)).for_each(|point| {
            let group = point.definition.group();
            selected(&group).then(|| desired.entry(group).or_default().push(point.definition.clone()));
        });
        let deployed = self.programs.get(&index).into_iter().flat_map(|program| &program.groups).filter(move |(group, _)| selected(group));
        desired.into_iter().merge_join_by(deployed, |(group, _), (sent, _)| group.cmp(sent)).filter_map(|group| match group {
            EitherOrBoth::Left(request) => Some(request),
            EitherOrBoth::Right((group, _)) => Some((group.clone(), Vec::new())),
            EitherOrBoth::Both((group, wanted), (_, sent)) => {
                let current = sent.acknowledged && sent.points.iter().eq_by(&wanted, Arc::ptr_eq);
                (!current).then_some((group, wanted))
            }
        })
    }

    fn bound_by(&self, index: usize) -> impl Iterator<Item = &Breakpoint> {
        let until = self.until.get(&index).map_or_default(Vec::as_slice);
        let requested = self.requested.iter();
        let active = match until {
            [] => Either::Left(requested),
            [_, ..] => {
                let temporary = || until.iter().map(|(point, _)| point);
                let positions = temporary().filter_map(|point| point.definition.resolution.try_as_source_ref().map(|at| (at, point))).collect::<HashMap<_, _>>();
                let requested = requested.map(move |point| point.definition.resolution.try_as_source_ref().and_then(|at| positions.get(at).copied()).unwrap_or(point));
                Either::Right(requested.chain(temporary()).unique_by(|point| Arc::as_ptr(&point.definition)))
            }
        };
        active.filter(move |own| own.definition.owned_by(index))
    }
}

#[derive(Debug)]
pub(crate) struct Restart {
    points: Vec<(Arc<Definition>, (BindingState, Option<u64>))>,
    exceptions: Option<Vec<ExceptionFilter>>,
}

impl Restart {
    pub(crate) async fn renew(&self, language: Language) -> Result<Registry, DerangError> {
        let specs = self.points.iter().filter(|(held, _)| !matches!(held.resolution, Resolution::Data(Some(_)))).map(|(held, _)| held.spec.clone()).collect();
        Registry::of(language, specs, self.exceptions.clone()).await
    }

    pub(crate) fn changes(&self, current: &Registry) -> Vec<Row> {
        let kept = self.points.iter().filter(|(was, _)| !matches!(was.resolution, Resolution::Data(Some(_))));
        let data = self.points.iter().filter(|(was, _)| matches!(was.resolution, Resolution::Data(Some(_))));
        let changed = iter::zip(kept, &current.requested).filter(|((was, state), now)| was.resolution.try_as_source_ref() != now.definition.resolution.try_as_source_ref() || *state != now.state());
        let rows = changed.map(|((was, _), now)| now.row(None).facts((was.resolution.try_as_source_ref() != now.definition.resolution.try_as_source_ref()).then(|| format!("was {}", was.name()))));
        rows.chain(data.map(|(own, _)| Row::new([format_args!("data {}", own.name())]).value("dropped with its process"))).collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECONCILIATION]

pub(crate) async fn edit(session: &Arc<Core>, Edit { add, remove, exceptions, .. }: Edit) -> Result<Vec<Row>, DerangError> {
    let selection = inspection::current(session, None, Demand::Recorded)?;
    let Selection { debuggee, index: active, .. } = &selection;
    let mut asked = Registry::of(session.start.language, add, exceptions).await?;
    asked.admits(debuggee, *active)?;
    let watched = asked.requested.iter_mut().filter_map(|point| {
        let Definition { spec, resolution } = Arc::make_mut(&mut point.definition);
        let data = resolution.try_as_data_mut()?;
        match &spec.target {
            BreakpointTarget::Data { watch, reference, .. } => Some((watch, *reference, data)),
            BreakpointTarget::Number { .. } | BreakpointTarget::Statement { .. } | BreakpointTarget::Function { .. } => None,
        }
    });
    stream::iter(watched)
        .map(Ok)
        .try_for_each(async |(watch, reference, data)| {
            let reference = selection.container(session, reference)?.reference;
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
    let mut watches = additions.requested.iter().filter_map(|point| match &point.definition.spec.target {
        BreakpointTarget::Data { watch, .. } => Some(watch),
        BreakpointTarget::Number { .. } | BreakpointTarget::Statement { .. } | BreakpointTarget::Function { .. } => None,
    });
    (!stopped).then(|| watches.next()).flatten().map_or(Ok(()), |watch| Err(Fault::Unwatched { watch: watch.clone() }))?;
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
    let sending = async |(groups, exception_update): (Vec<_>, Option<_>)| {
        let placed = stream::iter(groups).then(async |(group, points)| place(session, index, &debuggee, group, points).await);
        let caught = stream::iter(exception_update).then(async |wanted| exceptions::apply(session, index, &debuggee, wanted).await);
        let mut errors = placed.chain(caught).filter_map(async |result| result.err()).collect::<Vec<_>>().await.into_iter();
        match errors.next() {
            None => Ok(()),
            Some(error) if errors.len() == 0 => Err(error),
            Some(first) => Err(Fault::BreakpointUpdates { errors: NEVec::from((first, errors.collect())) }.into()),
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
    let _pending = DropGuard::new((), |()| {
        session.state.send_modify(|held| {
            held.registry.programs.get_mut(&index).into_iter().for_each(|program| program.changing = None);
        })
    });

    let connection = &debuggee.connection;
    let placed = match &group {
        Group::Source(source) => {
            let breakpoints = sent.iter().filter_map(|own| {
                let at = own.resolution.try_as_source_ref()?;
                Some(SourceBreakpoint { line: at.line, column: at.column, condition: own.spec.condition.clone(), hit_condition: own.spec.hit.clone(), log_message: own.log().cloned(), mode: None })
            });
            let asked = SetBreakpointsArguments { source: source.source(), breakpoints: Some(breakpoints.collect()), lines: None, source_modified: Some(false) };
            connection.request::<requests::SetBreakpoints>(asked).await?.breakpoints
        }
        Group::Function => {
            let breakpoints = sent.iter().filter_map(|own| match &own.spec.target {
                BreakpointTarget::Function { function } => Some(FunctionBreakpoint { name: function.clone(), condition: own.spec.condition.clone(), hit_condition: own.spec.hit.clone() }),
                BreakpointTarget::Number { .. } | BreakpointTarget::Statement { .. } | BreakpointTarget::Data { .. } => None,
            });
            connection.request::<requests::SetFunctionBreakpoints>(SetFunctionBreakpointsArguments { breakpoints: breakpoints.collect() }).await?.breakpoints
        }
        Group::Data => {
            let watchpoints = sent.iter().filter_map(|own| match (&own.spec.target, own.resolution.try_as_data_ref().and_then(Option::as_ref)) {
                (BreakpointTarget::Data { access, .. }, Some((_, data_id))) =>
                    Some(Ok(DataBreakpoint { data_id: data_id.clone(), access_type: *access, condition: own.spec.condition.clone(), hit_condition: own.spec.hit.clone() })),
                (BreakpointTarget::Data { watch, .. }, None) => Some(Err(Fault::Unwatched { watch: watch.clone() })),
                (BreakpointTarget::Number { .. } | BreakpointTarget::Statement { .. } | BreakpointTarget::Function { .. }, _) => None,
            });
            connection.request::<requests::SetDataBreakpoints>(SetDataBreakpointsArguments { breakpoints: watchpoints.collect::<Result<_, _>>()? }).await?.breakpoints
        }
    };

    session.state.send_modify(|held| {
        let Registry { requested, until, programs, .. } = &mut held.registry;
        let program = programs.entry(index).or_default();
        let changes = program.changing.take().unwrap_or_default();
        let bindings = iter::zip(&sent, placed)
            .filter_map(|(point, bound)| {
                let latest = bound.id.and_then(|id| changes.get(&id)).cloned().unwrap_or_else(|| Some(Binding::from(bound)));
                latest.map(|binding| (Arc::as_ptr(point), binding))
            })
            .collect::<HashMap<_, _>>();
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
    let source = BreakpointSource { file: file.clone(), log: None };
    let target = BreakpointTarget::Number { source, line: *line, column: None };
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
    let removed = session.state.send_if_modified(|held| {
        let waiting = &mut held.registry.until;
        let removed = waiting.get_mut(&index).is_some_and(|points| {
            points
                .extract_if(.., |(point, waiters)| {
                    Arc::ptr_eq(&point.definition, armed) && {
                        *waiters = waiters.strict_sub(1);
                        *waiters == 0
                    }
                })
                .next()
                .is_some()
        });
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
