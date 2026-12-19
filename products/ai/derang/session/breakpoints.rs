use core::mem::{self, Discriminant, DropGuard};
use core::{fmt, iter};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::error::Report;
use std::sync::Arc;

use camino::Utf8Path;
use dap_types::requests::{self, Request as _};
use dap_types::{
    BreakpointEvent, BreakpointEventReason, BreakpointReason, DataBreakpoint, DataBreakpointInfoArguments, ExceptionBreakMode, ExceptionFilterOptions, ExceptionOptions, ExceptionPathSegment,
    FunctionBreakpoint, SetBreakpointsArguments, SetDataBreakpointsArguments, SetExceptionBreakpointsArguments, SetFunctionBreakpointsArguments, SourceBreakpoint,
};
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use rasm_mcp::report::Row;
use serde::Deserialize;
use serde::de::IntoDeserializer as _;

use super::inspection::{self, Demand, Selection};
use super::{Cause, Core, Debuggee, SourcePath, Stop, wire_name};
use crate::adapter::Language;
use crate::errors::{DerangError, Fault};
use crate::tools::{BreakpointSource, BreakpointSpec, BreakpointTarget, Edit, ExceptionFilter, Location};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, derive_more::Display)]
#[display(rename_all = "lowercase")]
enum BindingState {
    Failed,
    Pending,
    Bound,
}

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "camelCase")]
enum DebugpyFilter {
    Raised,
    Uncaught,
    UserUnhandled,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct Binding {
    state: BindingState,
    id: Option<u64> = None,
    line: Option<u64> = None,
    message: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct Position {
    place: SourcePath,
    line: u64,
    column: Option<u64>,
}

#[derive(Debug, Clone)]
pub(super) struct Breakpoint {
    spec: BreakpointSpec,
    at: Option<Position>,
    data: Option<(usize, String)> = None,
    stops: u64 = 0,
    bindings: BTreeMap<usize, Binding> = BTreeMap::new(),
}

#[derive(Debug, Clone)]
pub(crate) struct Registry {
    pub(super) requested: Vec<Breakpoint>,
    pub(super) exceptions: Option<Vec<ExceptionFilter>> = None,
    until: BTreeMap<usize, Vec<(Breakpoint, usize)>> = BTreeMap::new(),
    caught: BTreeMap<usize, BTreeMap<String, Binding>> = BTreeMap::new(),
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

impl TryFrom<&ExceptionFilter> for ExceptionOptions {
    type Error = Fault;

    fn try_from(ExceptionFilter { filter, condition }: &ExceptionFilter) -> Result<Self, Fault> {
        let raise = DebugpyFilter::deserialize(filter.as_str().into_deserializer()).map_err(|source| Fault::Unconditioned { filter: filter.clone(), source })?;
        let break_mode = match raise {
            DebugpyFilter::Raised => ExceptionBreakMode::Always,
            DebugpyFilter::Uncaught => ExceptionBreakMode::Unhandled,
            DebugpyFilter::UserUnhandled => ExceptionBreakMode::UserUnhandled,
        };
        let path = iter::chain(["Python Exceptions"], condition.as_deref()).map(|name| ExceptionPathSegment { negate: None, names: vec![name.to_owned()] });
        Ok(Self { path: Some(path.collect()), break_mode })
    }
}

impl Breakpoint {
    async fn of(language: Language, spec: BreakpointSpec) -> Result<Self, DerangError> {
        let at = match &spec.target {
            BreakpointTarget::Number { source, line, column } => Some((SourcePath::of(language, &source.file)?, *line, *column)),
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
                Some((SourcePath::File(path), line, None))
            }
            BreakpointTarget::Function { .. } | BreakpointTarget::Data { .. } => None,
        };
        let at = at.map(|(place, number, column)| Position { place, line: u64::from(number), column: column.map(u64::from) });
        Ok(Self { spec, at, .. })
    }

    fn name(&self) -> impl fmt::Display {
        fmt::from_fn(|formatter| match (&self.at, &self.spec.target) {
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

    pub(super) fn owned_by(&self, index: usize) -> bool { self.data.as_ref().is_none_or(|&(program, _)| program == index) }

    const fn plain(&self) -> bool { self.at.is_some() && self.spec.condition.is_none() && self.spec.hit.is_none() && self.log().is_none() }

    fn group(&self) -> Either<&SourcePath, Discriminant<BreakpointTarget>> { self.at.as_ref().map_or_else(|| Either::Right(mem::discriminant(&self.spec.target)), |at| Either::Left(&at.place)) }

    const fn log(&self) -> Option<&String> {
        match &self.spec.target {
            BreakpointTarget::Number { source, .. } | BreakpointTarget::Statement { source, .. } => source.log.as_ref(),
            BreakpointTarget::Function { .. } | BreakpointTarget::Data { .. } => None,
        }
    }

    pub(super) fn supported(&self, debuggee: &Debuggee) -> Result<(), Fault> {
        match self.spec.target {
            BreakpointTarget::Function { .. } => require!(debuggee, supports_function_breakpoints),
            BreakpointTarget::Data { .. } => require!(debuggee, supports_data_breakpoints),
            BreakpointTarget::Number { .. } | BreakpointTarget::Statement { .. } => require!(debuggee, supports_log_points, self.log().is_some()),
        }?;
        require!(debuggee, supports_conditional_breakpoints, self.spec.condition.is_some())?;
        require!(debuggee, supports_hit_conditional_breakpoints, self.spec.hit.is_some())
    }

    fn hit_by(&self, index: usize, ids: &[i64]) -> bool { self.bindings.get(&index).and_then(|placed| placed.id).is_some_and(|id| ids.contains(&id.cast_signed())) }

    fn best_binding(&self) -> Option<&Binding> { self.bindings.values().max_by_key(|binding| binding.state) }

    fn state(&self) -> (BindingState, Option<u64>) {
        let best = self.best_binding();
        let state = match self.stops {
            0 => best.map_or(BindingState::Pending, |held| held.state),
            _ => BindingState::Bound,
        };
        let moved = best.and_then(|held| held.line).filter(|&bound| state == BindingState::Bound && self.at.as_ref().is_some_and(|at| at.line != bound));
        (state, moved)
    }

    pub(super) fn reported(&self, lead: Option<&Stop>, exited: bool) -> Option<Row> {
        match (lead, self.state().0) {
            (Some(stop), BindingState::Failed | BindingState::Pending | BindingState::Bound) =>
                (stop.originating_thread_stopped() && self.hit_by(stop.program, stop.event.hit_breakpoint_ids.as_deref()?)).then(|| self.row(None)),
            (None, BindingState::Bound) => (exited && self.stops == 0 && self.log().is_none()).then(|| self.row(Some("unhit"))),
            (None, BindingState::Failed | BindingState::Pending) => (exited && self.stops == 0).then(|| self.row(Some("unbound"))),
        }
    }

    fn row(&self, outcome: Option<&str>) -> Row {
        let (kind, watched) = match &self.spec.target {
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
        let BreakpointSpec { condition, hit, .. } = &self.spec;
        let [condition, hit, log] = [("if", condition.as_ref()), ("hit", hit.as_ref()), ("log", self.log())].map(|(term, held)| held.map(|held| format!("{term} {held}")));
        let facts = iter::chain([moved.map(|line| format!("moved to line {line}")), stopped, message], watched).chain([condition, hit, log]);
        Row::new(iter::chain(outcome, kind).map(Either::Left).chain([Either::Right(self.name())])).value(state).facts(facts.flatten())
    }
}

impl Registry {
    pub(crate) async fn of(language: Language, specs: Vec<BreakpointSpec>, exceptions: Option<Vec<ExceptionFilter>>) -> Result<Self, DerangError> {
        let read = stream::iter(specs).then(async |spec| {
            let checked = match &spec.target {
                BreakpointTarget::Number { source: BreakpointSource { file, .. }, .. } if Utf8Path::new(file).is_absolute() => Some(fs_err::tokio::metadata(file)),
                BreakpointTarget::Number { .. } | BreakpointTarget::Statement { .. } | BreakpointTarget::Function { .. } | BreakpointTarget::Data { .. } => None,
            };
            OptionFuture::from(checked).await.transpose()?;
            Breakpoint::of(language, spec).await
        });
        Ok(Self { requested: read.try_collect().await?, exceptions, .. })
    }

    pub(crate) async fn renew(&self, language: Language) -> Result<Self, DerangError> {
        let specs = self.requested.iter().filter(|held| held.data.is_none()).map(|held| held.spec.clone()).collect();
        Self::of(language, specs, self.exceptions.clone()).await
    }

    pub(super) const fn empty() -> Self { Self { requested: Vec::new(), exceptions: Some(Vec::new()), .. } }

    pub(crate) fn places(&self) -> Vec<SourcePath> { self.requested.iter().filter_map(|held| held.at.as_ref()).map(|at| &at.place).unique().cloned().collect() }

    pub(crate) fn changes_since(&self, before: &Self) -> Vec<Row> {
        let (data, kept): (Vec<_>, Vec<_>) = before.requested.iter().partition(|was| was.data.is_some());
        let changed = iter::zip(kept, &self.requested).filter(|(was, now)| was.at != now.at || was.state() != now.state());
        let rows = changed.map(|(was, now)| now.row(None).facts((was.at != now.at).then(|| format!("was {}", was.name()))));
        rows.chain(data.into_iter().map(|own| Row::new([format_args!("data {}", own.name())]).value("dropped with its process"))).collect()
    }

    pub(super) fn hit(&mut self, index: usize, ids: &[i64]) -> Option<Cause> {
        let reached = self.until.get(&index).is_some_and(|until| until.iter().any(|(held, _)| held.hit_by(index, ids)));
        let stopped = self.requested.iter_mut().filter(|held| held.hit_by(index, ids)).update(|held| held.stops = held.stops.strict_add(1)).count();
        iter::chain(reached.then_some(Cause::Until), (stopped > 0).then_some(Cause::Breakpoint)).max()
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
        self.caught.get_mut(&index).into_iter().for_each(|filters| filters.retain(keep));
    }

    fn bound_by(&self, index: usize) -> impl Iterator<Item = &Breakpoint> {
        let until = self.until.get(&index).map_or_default(Vec::as_slice);
        let requested = self.requested.iter().filter(move |own| until.iter().all(|(held, _)| held.at != own.at));
        requested.chain(until.iter().map(|(point, _)| point)).filter(move |own| own.owned_by(index))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) async fn edit(session: &Arc<Core>, Edit { add, remove, exceptions, .. }: Edit) -> Result<Vec<Row>, DerangError> {
    fn identity(own: &Breakpoint, active: usize) -> Either<&Position, (&BreakpointTarget, usize)> {
        own.at.as_ref().map_or_else(|| Either::Right((&own.spec.target, own.data.as_ref().map_or(active, |&(program, _)| program))), Either::Left)
    }
    let Selection { debuggee, index: active, .. } = inspection::current(session, None, Demand::Recorded)?;
    let mut asked = Registry::of(session.adapter.language, add, exceptions).await?;
    debuggee.admits(&asked, active)?;
    let watched = asked.requested.iter_mut().filter_map(|Breakpoint { spec, data, .. }| match &spec.target {
        BreakpointTarget::Data { watch, reference, .. } => Some((watch, *reference, data)),
        BreakpointTarget::Number { .. } | BreakpointTarget::Statement { .. } | BreakpointTarget::Function { .. } => None,
    });
    stream::iter(watched)
        .map(Ok)
        .try_for_each(async |(watch, reference, data)| {
            let resolving = DataBreakpointInfoArguments { variables_reference: Some(reference), name: watch.clone(), frame_id: None, bytes: None, as_address: None, mode: None };
            let info = debuggee.connection.request::<requests::DataBreakpointInfo>(resolving).await?;
            *data = Some((active, info.data_id.ok_or_else(|| Fault::Unwatchable { watch: watch.clone(), reason: info.description })?));
            Ok::<_, DerangError>(())
        })
        .await?;
    let targets = stream::iter(remove).then(|target| Breakpoint::of(session.adapter.language, BreakpointSpec { target, condition: None, hit: None }));
    let removed = targets.try_collect::<Vec<_>>().await?;
    let replacing = iter::chain(&asked.requested, &removed).map(|point| identity(point, active)).collect::<HashSet<_>>();
    let revise = |current: &mut super::State| -> Result<Vec<Breakpoint>, DerangError> {
        let programs = current.debuggees.iter().enumerate().skip(session.first_program());
        programs.filter(|&(index, own)| index != active && own.accepts_breakpoints()).try_for_each(|(index, own)| own.admits(&asked, index))?;
        let Registry { requested, exceptions: filters, .. } = &mut current.registry;
        let known = (!removed.is_empty()).then(|| requested.iter().map(|point| identity(point, active)).collect::<HashSet<_>>());
        let missing = known.and_then(|known| removed.iter().find(|point| !known.contains(&identity(point, active))));
        match missing {
            Some(unknown) => Err(Fault::Absent { given: unknown.name().to_string(), held: requested.iter().map(|point| point.name().to_string()).collect() }.into()),
            None => {
                let gone = requested.extract_if(.., |prior| replacing.contains(&identity(prior, active))).collect();
                requested.extend_from_slice(&asked.requested);
                *filters = asked.exceptions.clone().or_else(|| filters.take());
                Ok(gone)
            }
        }
    };
    let mut affected = Ok(Vec::new());
    let has_updates = (!replacing.is_empty() || asked.exceptions.is_some())
        && session.state.send_if_modified(|current| {
            let updates = revise(current);
            let accepted = updates.is_ok();
            affected = updates;
            accepted
        });
    asked.requested.extend(affected?);
    let changed = Arc::new(asked);
    let programs = has_updates.then(|| session.read(|held| 0..held.debuggees.len()));
    programs.into_iter().flatten().filter(|&index| index != active).for_each(|index| {
        let (owner, update) = (session.clone(), changed.clone());
        drop(session.tracker.spawn(async move {
            apply(&owner, index, Some(&update), None).await.unwrap_or_else(|error| owner.note(format_args!("program {index} breakpoint update failed: {}", Report::new(error))));
        }));
    });
    OptionFuture::from(has_updates.then(|| apply(session, active, Some(&changed), None))).await.transpose()?;
    let render = |registry: &Registry| {
        let caught = registry.caught.get(&active);
        let armed = effective_filters(session, &debuggee, registry.exceptions.as_deref());
        let filters = debuggee.capabilities.exception_breakpoint_filters.iter().flatten().map(|declared| {
            let placed = caught.and_then(|held| held.get(&declared.filter));
            let catch = armed.iter().find(|own| own.filter == declared.filter);
            let value = match (catch, placed) {
                (None, _) => Either::Left("unarmed"),
                (Some(_), None) => Either::Left("armed"),
                (Some(_), Some(placed)) => Either::Right(placed.state),
            };
            let condition = catch.and_then(|own| own.condition.as_ref()).map(|held| format!("if {held}"));
            let facts = [condition, placed.and_then(|held| held.message.clone()), declared.condition_description.as_ref().filter(|_| catch.is_none()).map(|form| format!("condition as {form}"))];
            Row::new(["exception", declared.filter.as_str()]).value(value).facts(facts.into_iter().flatten())
        });
        let unset = registry.requested.is_empty().then(|| Row::new(["breakpoints"]).value("none"));
        registry.requested.iter().map(|held| held.row(None)).chain(unset).chain(filters).collect()
    };
    Ok(session.read(|held| render(&held.registry)))
}

pub(super) async fn apply(session: &Core, index: usize, changed: Option<&Registry>, replacing: Option<&Registry>) -> Result<(), DerangError> {
    let edits = session.debuggee(index, |own| own.edits.clone())?;
    let _ordered = edits.lock().await;
    let debuggee = session.debuggee(index, Arc::clone)?;
    let unready = index < session.first_program() || !debuggee.accepts_breakpoints();
    let skipped = unready || (replacing.is_none() && session.read(|held| held.phase.ended()));
    let applied = async {
        let live = session.read(|held| held.registry.clone());
        let stated = replacing.unwrap_or(&live);
        let sending = stated.bound_by(index).into_group_map_by(|own| own.group());
        let candidates = match changed {
            Some(update) => Either::Left(update.requested.iter().filter(|own| own.owned_by(index))),
            None => Either::Right(live.bound_by(index)),
        };
        let groups = stream::iter(candidates.unique_by(|own| own.group()));
        groups.map(Ok).try_for_each(async |group| place(session, index, &debuggee, group, sending.get(&group.group()).map_or_default(Vec::as_slice)).await).await?;
        let declared = debuggee.capabilities.exception_breakpoint_filters.as_ref().is_some_and(|filters| !filters.is_empty());
        let excepting = declared && changed.is_none_or(|update| update.exceptions.is_some());
        OptionFuture::from(excepting.then(|| except(session, index, &debuggee, stated.exceptions.as_deref()))).await.transpose().map(drop)
    };
    OptionFuture::from((!skipped).then_some(applied)).await.unwrap_or(Ok(()))
}

async fn place(session: &Core, index: usize, debuggee: &Debuggee, group: &Breakpoint, sent: &[&Breakpoint]) -> Result<(), DerangError> {
    let placed = match &group.spec.target {
        BreakpointTarget::Number { source: BreakpointSource { file, .. }, .. } | BreakpointTarget::Statement { source: BreakpointSource { file, .. }, .. } => {
            let breakpoints = sent.iter().filter_map(|own| {
                let (condition, hit) = (own.spec.condition.clone(), own.spec.hit.clone());
                own.at.as_ref().map(|at| SourceBreakpoint { line: at.line, column: at.column, condition, hit_condition: hit, log_message: own.log().cloned(), mode: None })
            });
            let source = SourcePath::of(session.adapter.language, file)?.source();
            let asked = SetBreakpointsArguments { source, breakpoints: Some(breakpoints.collect()), lines: None, source_modified: Some(false) };
            Some(debuggee.connection.request::<requests::SetBreakpoints>(asked).await?.breakpoints)
        }
        BreakpointTarget::Function { .. } if debuggee.capabilities.supports_function_breakpoints == Some(true) => {
            let breakpoints = sent.iter().map(|own| {
                let (condition, hit) = (own.spec.condition.clone(), own.spec.hit.clone());
                FunctionBreakpoint { name: own.name().to_string(), condition, hit_condition: hit }
            });
            Some(debuggee.connection.request::<requests::SetFunctionBreakpoints>(SetFunctionBreakpointsArguments { breakpoints: breakpoints.collect() }).await?.breakpoints)
        }
        BreakpointTarget::Data { .. } if debuggee.capabilities.supports_data_breakpoints == Some(true) => {
            let watchpoints = sent.iter().filter_map(|own| match (&own.spec.target, &own.data) {
                (BreakpointTarget::Data { access, .. }, Some((_, data_id))) =>
                    Some(Ok(DataBreakpoint { data_id: data_id.clone(), access_type: *access, condition: own.spec.condition.clone(), hit_condition: own.spec.hit.clone() })),
                (BreakpointTarget::Data { watch, .. }, None) => Some(Err(Fault::Unwatched { watch: watch.clone() })),
                (BreakpointTarget::Number { .. } | BreakpointTarget::Statement { .. } | BreakpointTarget::Function { .. }, _) => None,
            });
            let asked = SetDataBreakpointsArguments { breakpoints: watchpoints.collect::<Result<_, _>>()? };
            Some(debuggee.connection.request::<requests::SetDataBreakpoints>(asked).await?.breakpoints)
        }
        BreakpointTarget::Function { .. } | BreakpointTarget::Data { .. } => None,
    };
    let bindings = placed.map(|answer| iter::zip(sent, answer).map(|(point, bound)| ((&point.spec, &point.at, &point.data), Binding::from(bound))).collect::<HashMap<_, _>>());
    bindings.into_iter().for_each(|bindings| {
        let update = |own: &mut Breakpoint| {
            let answer = bindings.get(&(&own.spec, &own.at, &own.data));
            own.bindings.remove(&index);
            own.bindings.extend(answer.map(|binding| (index, binding.clone())));
        };
        session.state.send_modify(|held| {
            let Registry { requested, until, .. } = &mut held.registry;
            let temporary = until.get_mut(&index).into_iter().flatten().map(|(point, _)| point);
            iter::chain(requested, temporary).filter(|own| own.group() == group.group() && own.owned_by(index)).for_each(update);
        });
    });
    Ok(())
}

async fn except(session: &Core, index: usize, debuggee: &Debuggee, stated: Option<&[ExceptionFilter]>) -> Result<(), DerangError> {
    let (plain, conditioned): (Vec<_>, Vec<_>) = effective_filters(session, debuggee, stated).into_iter().partition(|own| own.condition.is_none());
    let filters = plain.iter().map(|own| own.filter.clone()).collect();
    let (filter_options, exception_options) = match (conditioned.is_empty(), debuggee.capabilities.supports_exception_filter_options) {
        (true, _) => (None, None),
        (false, Some(true)) => (Some(conditioned.iter().map(|own| ExceptionFilterOptions { filter_id: own.filter.clone(), condition: own.condition.clone(), mode: None }).collect()), None),
        (false, Some(false) | None) => (None, Some(iter::chain(&plain, &conditioned).map(ExceptionOptions::try_from).collect::<Result<_, _>>()?)),
    };
    let asked = SetExceptionBreakpointsArguments { filters, filter_options, exception_options };
    let answers = debuggee.connection.request::<requests::SetExceptionBreakpoints>(asked).await?.breakpoints.unwrap_or_default();
    let caught = iter::zip(iter::chain(plain, conditioned).map(|own| own.filter), answers.into_iter().map(Binding::from)).collect::<BTreeMap<_, _>>();
    session.state.send_modify(|held| held.registry.caught.extend([(index, caught)]));
    Ok(())
}

pub(super) async fn until(session: &Arc<Core>, index: usize, Location { file, line }: &Location) -> Result<DropGuard<Registry, impl FnOnce(Registry)>, DerangError> {
    let source = BreakpointSource { file: file.clone(), log: None };
    let target = BreakpointTarget::Number { source, line: *line, column: None };
    let asked = Breakpoint::of(session.adapter.language, BreakpointSpec { target, condition: None, hit: None }).await?;
    let position = asked.at.clone();
    let mut armed = Registry { requested: vec![asked], .. };
    let added = session.state.send_if_modified(|held| {
        let Registry { requested, until, .. } = &mut held.registry;
        let waiting = until.entry(index).or_default();
        let joined = waiting.iter_mut().find(|(point, _)| armed.requested.iter().any(|own| own.at == point.at)).map(|(_, waiters)| *waiters = waiters.strict_add(1)).is_some();
        let covered =
            requested.iter().any(|set| armed.requested.iter().any(|own| own.at == set.at) && set.plain() && set.bindings.get(&index).is_some_and(|binding| binding.state != BindingState::Failed));
        _ = (!joined && covered).then(|| armed.requested.clear());
        waiting.extend(armed.requested.iter().filter(|_| !joined).cloned().map(|point| (point, 1)));
        !joined && !armed.requested.is_empty()
    });
    let owner = session.clone();
    let guard = DropGuard::new(armed, move |left| {
        drop(session.tracker.spawn(async move { forget(&owner, index, &left).await.unwrap_or_else(|error| owner.note(format_args!("run-until breakpoint unremoved: {}", Report::new(error)))) }));
    });
    let edits = session.debuggee(index, |own| own.edits.clone())?;
    OptionFuture::from(added.then(|| apply(session, index, Some(&guard), None))).await.transpose()?;
    drop(edits.lock().await);
    let failed = session.read(|held| {
        let registry = &held.registry;
        let temporary = registry.until.get(&index).into_iter().flatten().map(|(point, _)| point);
        let candidate = temporary.chain(&registry.requested).find(|own| own.at == position && own.plain());
        let binding = candidate.and_then(|own| own.bindings.get(&index));
        let unusable = binding.is_none_or(|bound| bound.state == BindingState::Failed);
        unusable.then(|| binding.and_then(|bound| bound.message.clone()).unwrap_or_else(|| format!("cannot bind {file}:{line}")))
    });
    match failed {
        Some(detail) => {
            forget(session, index, &DropGuard::dismiss(guard)).await?;
            Err(Fault::Refused { command: requests::SetBreakpoints::COMMAND, message: None, detail: Some(detail) }.into())
        }
        None => Ok(guard),
    }
}

pub(super) async fn forget(session: &Core, index: usize, armed: &Registry) -> Result<(), DerangError> {
    let removed = session.state.send_if_modified(|held| {
        let released = held.registry.until.get_mut(&index).into_iter().flatten().filter(|(point, _)| armed.requested.iter().any(|own| own.at == point.at));
        released.for_each(|(_, waiters)| *waiters = waiters.strict_sub(1));
        held.registry.until.get_mut(&index).is_some_and(|waiting| waiting.extract_if(.., |(_, waiters)| *waiters == 0).count() > 0)
    });
    OptionFuture::from(removed.then(|| apply(session, index, Some(armed), None))).await.unwrap_or(Ok(()))
}

fn effective_filters(session: &Core, debuggee: &Debuggee, stated: Option<&[ExceptionFilter]>) -> Vec<ExceptionFilter> {
    let declared = debuggee.capabilities.exception_breakpoint_filters.iter().flatten();
    let defaults =
        || declared.filter(|filter| session.adapter.language.arms_by_default(&session.start.target, filter)).map(|filter| ExceptionFilter { filter: filter.filter.clone(), condition: None }).collect();
    stated.map_or_else(defaults, <[ExceptionFilter]>::to_vec)
}
