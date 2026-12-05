use core::iter;
use core::mem::{self, Discriminant, DropGuard};
use std::collections::BTreeMap;
use std::error::Report;
use std::sync::Arc;

use camino::Utf8Path;
use dap_types::requests::{self, Request as _};
use dap_types::{
    BreakpointEvent, BreakpointEventReason, BreakpointReason, Capabilities, DataBreakpoint, DataBreakpointInfoArguments, ExceptionBreakMode, ExceptionFilterOptions, ExceptionOptions,
    ExceptionPathSegment, FunctionBreakpoint, SetBreakpointsArguments, SetDataBreakpointsArguments, SetExceptionBreakpointsArguments, SetFunctionBreakpointsArguments, SourceBreakpoint,
};
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use rasm_mcp::Row;
use serde::Deserialize;
use serde::de::IntoDeserializer as _;

use super::inspection::{self, Selection};
use super::{Cause, Core, Debuggee, SourcePath, Stage, wire_name};
use crate::adapter::Language;
use crate::tools::{BreakpointSource, BreakpointSpec, Edit, ExceptionFilter, Location, Trigger};
use crate::{DerangError, Fault};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub(super) enum BindingState {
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

#[derive(Debug, Clone, PartialEq, Eq)]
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
    pub(super) stops: u64 = 0,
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
        let (place, number, column) = match &spec {
            BreakpointSpec::Number { source, line, column } => (SourcePath::of(language, &source.file)?, *line, *column),
            BreakpointSpec::Statement { source, statement, near } => {
                let SourcePath::File(path) = SourcePath::of(language, &source.file)? else {
                    return Err(Fault::Named { name: source.file.clone() }.into());
                };
                let (text, wanted) = (fs_err::tokio::read_to_string(&path).await?, statement.trim());
                let holding = iter::zip(1_u32.., text.lines().map(str::trim)).filter(|(_, line)| line.contains(wanted));
                let lines = holding.max_set_by_key(|(_, line)| *line == wanted).into_iter().map(|(number, _)| number).collect_vec();
                let nearest = lines.iter().copied().min_by_key(|line| near.map(|near| line.abs_diff(near))).filter(|_| near.is_some() || lines.len() == 1);
                let line = nearest.ok_or_else(|| Fault::Statement { statement: wanted.to_owned(), file: path.clone(), lines })?;
                (SourcePath::File(path), line, None)
            }
            BreakpointSpec::Function { .. } | BreakpointSpec::Data { .. } => {
                return Ok(Self { spec, at: None, .. });
            }
        };
        let at = Some(Position { place, line: u64::from(number), column: column.map(u64::from) });
        Ok(Self { spec, at, .. })
    }

    fn name(&self) -> String {
        let (BreakpointSpec::Number { source: BreakpointSource { file: name, .. }, .. }
        | BreakpointSpec::Statement { source: BreakpointSource { file: name, .. }, .. }
        | BreakpointSpec::Function { function: name, .. }
        | BreakpointSpec::Data { watch: name, .. }) = &self.spec;
        self.at.as_ref().map_or_else(|| name.clone(), |Position { place, line, column }| iter::chain([place.to_string(), line.to_string()], column.map(|column| column.to_string())).join(":"))
    }

    fn group(&self) -> Either<&SourcePath, Discriminant<BreakpointSpec>> { self.at.as_ref().map_or_else(|| Either::Right(mem::discriminant(&self.spec)), |at| Either::Left(&at.place)) }

    fn same(&self, other: &Self) -> bool {
        match &self.spec {
            BreakpointSpec::Number { .. } | BreakpointSpec::Statement { .. } => self.at == other.at,
            BreakpointSpec::Function { function, .. } => matches!(&other.spec, BreakpointSpec::Function { function: given, .. } if function == given),
            BreakpointSpec::Data { watch, reference, access, .. } => {
                let program = self.data.as_ref().map(|(index, _)| index);
                let other_program = other.data.as_ref().map(|(index, _)| index);
                matches!(&other.spec, BreakpointSpec::Data { watch: given, reference: given_ref, access: given_access, .. }
                    if (watch, reference, access, program) == (given, given_ref, given_access, other_program))
            }
        }
    }

    pub(super) fn log(&self) -> Option<&String> { self.spec.source().and_then(|source| source.log.as_ref()) }

    fn capabilities(&self) -> impl Iterator<Item = Capabilities> {
        let Trigger { condition, hit } = self.spec.trigger();
        let kind = match &self.spec {
            BreakpointSpec::Number { .. } | BreakpointSpec::Statement { .. } => self.log().map(|_| Capabilities { supports_log_points: Some(true), ..Capabilities::default() }),
            BreakpointSpec::Function { .. } => Some(Capabilities { supports_function_breakpoints: Some(true), ..Capabilities::default() }),
            BreakpointSpec::Data { .. } => Some(Capabilities { supports_data_breakpoints: Some(true), ..Capabilities::default() }),
        };
        let conditional = condition.as_ref().map(|_| Capabilities { supports_conditional_breakpoints: Some(true), ..Capabilities::default() });
        let counted = hit.as_ref().map(|_| Capabilities { supports_hit_conditional_breakpoints: Some(true), ..Capabilities::default() });
        [kind, conditional, counted].into_iter().flatten()
    }

    fn watchpoint(&self) -> Option<Result<DataBreakpoint, Fault>> {
        let BreakpointSpec::Data { watch, access, trigger: Trigger { condition, hit }, .. } = &self.spec else {
            return None;
        };
        let resolved = self.data.as_ref().map(|(_, id)| id.clone()).ok_or_else(|| Fault::Unwatched { watch: watch.clone() });
        Some(resolved.map(|data_id| DataBreakpoint { data_id, access_type: *access, condition: condition.clone(), hit_condition: hit.clone() }))
    }

    pub(super) fn hit_by(&self, index: usize, ids: &[i64]) -> bool { self.bindings.get(&index).and_then(|placed| placed.id).is_some_and(|id| ids.contains(&id.cast_signed())) }

    fn best_binding(&self) -> Option<&Binding> { self.bindings.values().max_by_key(|binding| binding.state) }

    pub(super) fn state(&self) -> (BindingState, Option<u64>) {
        let best = self.best_binding();
        let state = if self.stops > 0 { BindingState::Bound } else { best.map_or(BindingState::Pending, |held| held.state) };
        let moved = best.and_then(|held| held.line).filter(|bound| state == BindingState::Bound && self.at.as_ref().is_some_and(|at| at.line != *bound));
        (state, moved)
    }

    pub(super) fn row(&self, outcome: Option<&str>) -> Row {
        let (kind, watched) = match &self.spec {
            BreakpointSpec::Number { .. } | BreakpointSpec::Statement { .. } => (outcome.is_none().then_some("breakpoint"), [None, None]),
            BreakpointSpec::Function { .. } => (Some("function"), [None, None]),
            BreakpointSpec::Data { reference, access, .. } => (Some("data"), [Some(format!("ref {reference}")), access.as_ref().map(wire_name)]),
        };
        let stopped = match self.stops {
            0 => None,
            1 => Some("stopped 1 time".to_owned()),
            stops => Some(format!("stopped {stops} times")),
        };
        let (state, moved) = self.state();
        let message = self.best_binding().filter(|held| held.state == state).and_then(|held| held.message.clone());
        let Trigger { condition, hit } = self.spec.trigger();
        let [condition, hit, log] = [("if", condition.as_ref()), ("hit", hit.as_ref()), ("log", self.log())].map(|(term, held)| held.map(|held| format!("{term} {held}")));
        let facts = iter::chain([moved.map(|line| format!("moved to line {line}")), stopped, message], watched).chain([condition, hit, log]);
        Row::new(iter::chain(outcome, kind).map(str::to_owned).chain([self.name()])).value(state).facts(facts.flatten())
    }
}

impl Registry {
    pub(crate) async fn of(language: Language, specs: &[BreakpointSpec], exceptions: Option<Vec<ExceptionFilter>>) -> Result<Self, DerangError> {
        let read = stream::iter(specs).then(async |spec| {
            if let BreakpointSpec::Number { source: BreakpointSource { file, .. }, .. } = spec
                && Utf8Path::new(file).is_absolute()
            {
                fs_err::tokio::metadata(file).await?;
            }
            Breakpoint::of(language, spec.clone()).await
        });
        Ok(Self { requested: read.try_collect().await?, exceptions, .. })
    }

    pub(crate) async fn renew(&self, language: Language) -> Result<Self, DerangError> {
        let specs = self.requested.iter().filter(|held| held.data.is_none()).map(|held| held.spec.clone()).collect_vec();
        Self::of(language, &specs, self.exceptions.clone()).await
    }

    pub(super) const fn empty() -> Self { Self { requested: Vec::new(), exceptions: Some(Vec::new()), .. } }

    pub(crate) fn places(&self) -> Vec<SourcePath> { self.requested.iter().filter_map(|held| held.at.as_ref()).map(|at| at.place.clone()).unique().collect() }

    pub(super) fn capabilities(&self) -> impl Iterator<Item = Capabilities> { self.requested.iter().flat_map(Breakpoint::capabilities) }

    pub(crate) fn changes_since(&self, before: &Self) -> Vec<Row> {
        let (data, kept): (Vec<_>, Vec<_>) = before.requested.iter().partition(|was| was.data.is_some());
        let changed = iter::zip(kept, &self.requested).filter(|(was, now)| was.at != now.at || was.state() != now.state());
        let rows = changed.map(|(was, now)| now.row(None).facts((was.at != now.at).then(|| format!("was {}", was.name()))));
        rows.chain(data.into_iter().map(|own| Row::new(["data".to_owned(), own.name()]).value("dropped with its process"))).collect()
    }

    pub(super) fn hit(&mut self, index: usize, ids: &[i64]) -> Option<Cause> {
        let reached = self.until.get(&index).is_some_and(|until| until.iter().any(|(held, _)| held.hit_by(index, ids)));
        let stopping = self.requested.iter_mut().filter(|held| held.hit_by(index, ids));
        stopping.fold(reached.then_some(Cause::Until), |cause, held| {
            held.stops = held.stops.saturating_add(1);
            cause.max(Some(Cause::Breakpoint))
        })
    }

    pub(super) fn changed(&mut self, index: usize, event: &BreakpointEvent) {
        let Some(id) = event.breakpoint.id else {
            return;
        };
        let until = self.until.get_mut(&index).into_iter().flatten().map(|(point, _)| point);
        let placed = iter::chain(&mut self.requested, until).filter(|held| held.bindings.get(&index).is_some_and(|placed| placed.id == Some(id)));
        placed.for_each(|held| match event.reason {
            BreakpointEventReason::Removed => drop(held.bindings.remove(&index)),
            _ => drop(held.bindings.insert(index, event.breakpoint.clone().into())),
        });
        if let Some(caught) = self.caught.get_mut(&index) {
            caught.retain(|_, binding| match (binding.id == Some(id), &event.reason) {
                (false, _) => true,
                (true, BreakpointEventReason::Removed) => false,
                (true, _) => {
                    *binding = event.breakpoint.clone().into();
                    true
                }
            });
        }
    }

    fn merge(&mut self, removed: &[String], changed: &mut Self) -> Result<(), Fault> {
        let held = self.requested.iter().map(Breakpoint::name).collect_vec();
        if let Some(given) = removed.iter().find(|name| !held.contains(name)) {
            return Err(Fault::Absent { given: given.clone(), held });
        }
        let gone = self.requested.extract_if(.., |requested| removed.contains(&requested.name()) || changed.requested.iter().any(|added| added.same(requested)));
        let gone = gone.collect_vec();
        self.requested.extend_from_slice(&changed.requested);
        self.exceptions = changed.exceptions.clone().or_else(|| self.exceptions.take());
        changed.requested.extend(gone);
        Ok(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) async fn edit(session: &Arc<Core>, Edit { add, remove, exceptions, .. }: Edit) -> Result<Vec<Row>, DerangError> {
    let Selection { debuggee, index: active, .. } = inspection::current(session, None, false)?;
    let mut asked = Registry::of(session.adapter.language, &add, exceptions).await?;
    asked.capabilities().try_for_each(|wanted| debuggee.require(&wanted))?;
    debuggee.check_filters(asked.exceptions.as_deref().unwrap_or_default())?;
    for Breakpoint { spec, data, .. } in &mut asked.requested {
        let BreakpointSpec::Data { watch, reference, .. } = spec else {
            continue;
        };
        let resolving = DataBreakpointInfoArguments { variables_reference: Some(*reference), name: watch.clone(), frame_id: None, bytes: None, as_address: None, mode: None };
        let info = debuggee.connection.request::<requests::DataBreakpointInfo>(resolving).await?;
        let id = info.data_id.ok_or_else(|| Fault::Unwatchable { watch: watch.clone(), reason: info.description })?;
        *data = Some((active, id));
    }
    let mut merged = Ok(());
    session.state.send_modify(|held| merged = held.registry.merge(&remove, &mut asked));
    merged?;
    let changed = Arc::new(asked);
    if changed.exceptions.is_some() || !changed.requested.is_empty() {
        for index in (0..session.read(|held| held.debuggees.len())).filter(|index| *index != active) {
            let (owner, update) = (Arc::clone(session), Arc::clone(&changed));
            session.tracker.spawn(async move {
                apply(&owner, index, Some(&update), None).await.unwrap_or_else(|error| owner.note(format_args!("program {index} breakpoint update failed: {}", Report::new(error))));
            });
        }
        apply(session, active, Some(&changed), None).await?;
    }
    let registry = session.read(|held| held.registry.clone());
    let caught = registry.caught.get(&active);
    let armed = effective_filters(session, &debuggee, registry.exceptions.as_deref());
    let filters = debuggee.capabilities.exception_breakpoint_filters.iter().flatten().map(|declared| {
        let placed = caught.and_then(|held| held.get(&declared.filter));
        let catch = armed.iter().find(|own| own.filter == declared.filter);
        let value = match (catch, placed) {
            (None, _) => "unarmed".to_owned(),
            (Some(_), None) => "armed".to_owned(),
            (Some(_), Some(placed)) => placed.state.to_string(),
        };
        let condition = catch.and_then(|own| own.condition.as_ref()).map(|held| format!("if {held}"));
        let facts = [condition, placed.and_then(|held| held.message.clone()), declared.condition_description.as_ref().filter(|_| catch.is_none()).map(|form| format!("condition as {form}"))];
        Row::new(["exception", declared.filter.as_str()]).value(value).facts(facts.into_iter().flatten())
    });
    let unset = registry.requested.is_empty().then(|| Row::new(["breakpoints"]).value("none"));
    Ok(registry.requested.iter().map(|held| held.row(None)).chain(unset).chain(filters).collect())
}

pub(super) async fn apply(session: &Core, index: usize, changed: Option<&Registry>, replacing: Option<&Registry>) -> Result<(), DerangError> {
    let edits = session.debuggee(index)?.edits;
    let _ordered = edits.lock().await;
    let debuggee = session.debuggee(index)?;
    let unready = index < session.first_program() || debuggee.stage < Stage::Initialized || debuggee.connection.is_closed();
    if unready || (replacing.is_none() && session.read(|held| held.phase.ended())) {
        return Ok(());
    }
    let live = session.read(|held| held.registry.clone());
    let [every, sending] = [&live, replacing.unwrap_or(&live)].map(|registry| {
        let until = registry.until.get(&index).map_or_default(Vec::as_slice);
        let requested = registry.requested.iter().filter(|own| until.iter().all(|(held, _)| held.at != own.at));
        requested.chain(until.iter().map(|(point, _)| point)).collect_vec()
    });
    let owned = |own: &&Breakpoint| own.data.as_ref().is_none_or(|(program, _)| *program == index);
    let groups = changed.map_or(every, |update| update.requested.iter().collect()).into_iter().filter(owned).unique_by(|own| own.group());
    for group in groups {
        let sent = sending.iter().copied().filter(owned).filter(|own| own.group() == group.group()).collect_vec();
        let placed = match &group.spec {
            BreakpointSpec::Number { source: BreakpointSource { file, .. }, .. } | BreakpointSpec::Statement { source: BreakpointSource { file, .. }, .. } => {
                let breakpoints = sent.iter().filter_map(|own| {
                    let Trigger { condition, hit } = own.spec.trigger().clone();
                    own.at.as_ref().map(|at| SourceBreakpoint { line: at.line, column: at.column, condition, hit_condition: hit, log_message: own.log().cloned(), mode: None })
                });
                let source = SourcePath::of(session.adapter.language, file)?.source();
                let asked = SetBreakpointsArguments { source, breakpoints: Some(breakpoints.collect()), lines: None, source_modified: Some(false) };
                debuggee.connection.request::<requests::SetBreakpoints>(asked).await?.breakpoints.into_iter().map(Binding::from).collect_vec()
            }
            BreakpointSpec::Function { .. } if debuggee.capabilities.supports_function_breakpoints == Some(true) => {
                let breakpoints = sent
                    .iter()
                    .map(|own| {
                        let Trigger { condition, hit } = own.spec.trigger().clone();
                        FunctionBreakpoint { name: own.name(), condition, hit_condition: hit }
                    })
                    .collect();
                let asked = SetFunctionBreakpointsArguments { breakpoints };
                debuggee.connection.request::<requests::SetFunctionBreakpoints>(asked).await?.breakpoints.into_iter().map(Binding::from).collect()
            }
            BreakpointSpec::Data { .. } if debuggee.capabilities.supports_data_breakpoints == Some(true) => {
                let asked = SetDataBreakpointsArguments { breakpoints: sent.iter().filter_map(|own| own.watchpoint()).collect::<Result<_, _>>()? };
                debuggee.connection.request::<requests::SetDataBreakpoints>(asked).await?.breakpoints.into_iter().map(Binding::from).collect()
            }
            BreakpointSpec::Function { .. } | BreakpointSpec::Data { .. } => continue,
        };
        session.state.send_modify(|held| {
            let Registry { requested, until, .. } = &mut held.registry;
            let temporary = until.get_mut(&index).into_iter().flatten().map(|(point, _)| point);
            for own in iter::chain(requested, temporary).filter(|own| own.group() == group.group() && own.data.as_ref().is_none_or(|(program, _)| *program == index)) {
                let answer = iter::zip(&sent, &placed).find(|(request, _)| request.at == own.at && request.spec == own.spec && request.data == own.data);
                own.bindings.remove(&index);
                own.bindings.extend(answer.map(|(_, binding)| (index, binding.clone())));
            }
        });
    }
    let declared = debuggee.capabilities.exception_breakpoint_filters.as_ref().is_some_and(|filters| !filters.is_empty());
    if declared && changed.is_none_or(|update| update.exceptions.is_some()) {
        let stated = replacing.unwrap_or(&live).exceptions.as_deref();
        let (plain, conditioned): (Vec<_>, Vec<_>) = effective_filters(session, &debuggee, stated).into_iter().partition(|own| own.condition.is_none());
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
    }
    Ok(())
}

pub(super) async fn until(session: &Arc<Core>, index: usize, Location { file, line }: &Location) -> Result<DropGuard<Registry, impl FnOnce(Registry)>, DerangError> {
    let source = BreakpointSource { file: file.clone(), log: None, trigger: Trigger::default() };
    let asked = Breakpoint::of(session.adapter.language, BreakpointSpec::Number { source, line: *line, column: None }).await?;
    let position = asked.at.clone();
    let mut armed = Registry { requested: vec![asked], .. };
    let mut added = false;
    session.state.send_modify(|held| {
        let until = held.registry.until.entry(index).or_default();
        if let Some((_, waiters)) = until.iter_mut().find(|(point, _)| point.at == position) {
            *waiters += 1;
            return;
        }
        let active = |set: &Breakpoint| set.capabilities().next().is_none() && set.bindings.get(&index).is_some_and(|binding| binding.state != BindingState::Failed);
        armed.requested.retain(|own| !held.registry.requested.iter().any(|set| set.at == own.at && active(set)));
        added = !armed.requested.is_empty();
        until.extend(armed.requested.iter().cloned().map(|point| (point, 1)));
    });
    let owner = Arc::clone(session);
    let guard = DropGuard::new(armed, move |left| {
        drop(session.tracker.spawn(async move { forget(&owner, index, &left).await.unwrap_or_else(|error| owner.note(format_args!("run-until breakpoint unremoved: {}", Report::new(error)))) }));
    });
    if added {
        apply(session, index, Some(&guard), None).await?;
    } else {
        drop(session.debuggee(index)?.edits.lock().await);
    }
    let failed = session.read(|held| {
        let registry = &held.registry;
        let temporary = registry.until.get(&index).into_iter().flatten().map(|(point, _)| point);
        let candidate = temporary.chain(&registry.requested).find(|own| own.at == position && own.capabilities().next().is_none());
        let binding = candidate.and_then(|own| own.bindings.get(&index));
        let unusable = binding.is_none_or(|bound| bound.state == BindingState::Failed);
        unusable.then(|| binding.and_then(|bound| bound.message.clone()).unwrap_or_else(|| format!("cannot bind {file}:{line}")))
    });
    if let Some(detail) = failed {
        forget(session, index, &DropGuard::dismiss(guard)).await?;
        return Err(Fault::Refused { command: requests::SetBreakpoints::COMMAND, message: None, detail: Some(detail) }.into());
    }
    Ok(guard)
}

pub(super) async fn forget(session: &Core, index: usize, armed: &Registry) -> Result<(), DerangError> {
    let mut removed = false;
    session.state.send_modify(|held| {
        let Some(waiting) = held.registry.until.get_mut(&index) else { return };
        waiting.retain_mut(|(point, waiters)| {
            if armed.requested.iter().any(|own| own.at == point.at) {
                *waiters -= 1;
                removed |= *waiters == 0;
            }
            *waiters > 0
        });
    });
    if removed { apply(session, index, Some(armed), None).await } else { Ok(()) }
}

fn effective_filters(session: &Core, debuggee: &Debuggee, stated: Option<&[ExceptionFilter]>) -> Vec<ExceptionFilter> {
    let declared = debuggee.capabilities.exception_breakpoint_filters.iter().flatten();
    let defaults =
        || declared.filter(|filter| session.adapter.language.arms_by_default(&session.start.target, filter)).map(|filter| ExceptionFilter { filter: filter.filter.clone(), condition: None }).collect();
    stated.map_or_else(defaults, <[ExceptionFilter]>::to_vec)
}
