use core::iter;
use core::mem::{self, Discriminant, DropGuard};
use std::collections::BTreeMap;
use std::error::Report;
use std::sync::Arc;

use camino::Utf8Path;
use dap_types::{
    Breakpoint, BreakpointEvent, BreakpointEventReason, BreakpointReason, Capabilities, DataBreakpoint, DataBreakpointInfoArguments, ExceptionBreakMode, ExceptionFilterOptions, ExceptionOptions,
    ExceptionPathSegment, FunctionBreakpoint, SetBreakpointsArguments, SetDataBreakpointsArguments, SetExceptionBreakpointsArguments, SetFunctionBreakpointsArguments, SourceBreakpoint, requests,
};
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use rasm_mcp::Row;
use serde::Deserialize;
use serde::de::IntoDeserializer as _;

use super::inspection::{self, Selected};
use super::{Cause, Core, Debuggee, Place, Stage, spelled};
use crate::adapter::Language;
use crate::tools::{Catch, Edit, Line, Location, Point, Spec};
use crate::{DerangError, Fault};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub(super) enum Binding {
    Failed,
    Pending,
    Bound,
}

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Raise {
    Raised,
    Uncaught,
    UserUnhandled,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct Placement {
    binding: Binding,
    id: Option<u64> = None,
    line: Option<u64> = None,
    message: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Position {
    place: Place,
    line: u64,
    column: Option<u64>,
}

#[derive(Debug, Clone)]
pub(super) struct Requested {
    spec: Spec,
    at: Option<Position>,
    data: Option<String> = None,
    pub(super) stops: u64 = 0,
    placements: BTreeMap<usize, Placement> = BTreeMap::new(),
}

#[derive(Debug, Clone)]
pub(crate) struct Registry {
    pub(super) requested: Vec<Requested>,
    pub(super) exceptions: Option<Vec<Catch>> = None,
    until: BTreeMap<usize, Vec<Requested>> = BTreeMap::new(),
    caught: BTreeMap<usize, BTreeMap<String, Placement>> = BTreeMap::new(),
}

impl From<Breakpoint> for Placement {
    fn from(Breakpoint { id, verified, message, line, reason, .. }: Breakpoint) -> Self {
        let binding = match (verified, reason) {
            (true, _) => Binding::Bound,
            (false, Some(BreakpointReason::Failed)) => Binding::Failed,
            (false, Some(BreakpointReason::Pending) | None) => Binding::Pending,
        };
        Self { binding, id, line, message }
    }
}

impl TryFrom<&Catch> for ExceptionOptions {
    type Error = Fault;

    fn try_from(Catch { filter, condition }: &Catch) -> Result<Self, Fault> {
        let raise = Raise::deserialize(filter.as_str().into_deserializer()).map_err(|source| Fault::Unconditioned { filter: filter.clone(), source })?;
        let break_mode = match raise {
            Raise::Raised => ExceptionBreakMode::Always,
            Raise::Uncaught => ExceptionBreakMode::Unhandled,
            Raise::UserUnhandled => ExceptionBreakMode::UserUnhandled,
        };
        let path = iter::chain(["Python Exceptions"], condition.as_deref()).map(|name| ExceptionPathSegment { negate: None, names: vec![name.to_owned()] });
        Ok(Self { path: Some(path.collect()), break_mode })
    }
}

impl Requested {
    async fn of(language: Language, spec: Spec) -> Result<Self, DerangError> {
        let Point::Source { file, line: given, .. } = &spec.point else { return Ok(Self { spec, at: None, .. }) };
        let place = Place::of(language, file)?;
        let (number, column) = match (&place, given) {
            (Place::File(_) | Place::Named(_), Line::Number { line, column }) => (*line, *column),
            (Place::Named(name), Line::Statement { .. }) => return Err(Fault::Named { name: name.clone() }.into()),
            (Place::File(path), Line::Statement { statement, near }) => {
                let (text, wanted) = (fs_err::tokio::read_to_string(path).await?, statement.trim());
                let holding = iter::zip(1_u32.., text.lines().map(str::trim)).filter(|(_, line)| line.contains(wanted));
                let lines = holding.max_set_by_key(|(_, line)| *line == wanted).into_iter().map(|(number, _)| number).collect_vec();
                let nearest = lines.iter().copied().min_by_key(|line| near.map(|near| line.abs_diff(near))).filter(|_| near.is_some() || lines.len() == 1);
                (nearest.ok_or_else(|| Fault::Statement { statement: wanted.to_owned(), file: path.clone(), lines })?, None)
            }
        };
        let at = Some(Position { place, line: u64::from(number), column: column.map(u64::from) });
        Ok(Self { spec, at, .. })
    }

    fn name(&self) -> String {
        let (Point::Source { file: name, .. } | Point::Function { function: name } | Point::Data { watch: name, .. }) = &self.spec.point;
        self.at.as_ref().map_or_else(|| name.clone(), |Position { place, line, column }| iter::chain([place.to_string(), line.to_string()], column.map(|column| column.to_string())).join(":"))
    }

    fn group(&self) -> (Discriminant<Point>, Option<&Place>) { (mem::discriminant(&self.spec.point), self.at.as_ref().map(|at| &at.place)) }

    fn same(&self, other: &Self) -> bool { self.at == other.at && (self.at.is_some() || self.spec.point == other.spec.point) }

    fn matches(&self, asked: &Self) -> bool {
        let covered = iter::zip(&self.at, &asked.at).any(|(held, at)| {
            let placed = held.line == at.line || self.placements.values().any(|placed| placed.line == Some(at.line));
            placed && held.place == at.place && (at.column.is_none() || held.column == at.column)
        });
        covered || self.same(asked)
    }

    pub(super) const fn log(&self) -> Option<&String> {
        let Point::Source { log, .. } = &self.spec.point else { return None };
        log.as_ref()
    }

    fn capabilities(&self) -> impl Iterator<Item = Capabilities> {
        let Spec { point, condition, hit } = &self.spec;
        let kind = match point {
            Point::Source { log, .. } => log.as_ref().map(|_| Capabilities { supports_log_points: Some(true), ..Capabilities::default() }),
            Point::Function { .. } => Some(Capabilities { supports_function_breakpoints: Some(true), ..Capabilities::default() }),
            Point::Data { .. } => Some(Capabilities { supports_data_breakpoints: Some(true), ..Capabilities::default() }),
        };
        let conditional = condition.as_ref().map(|_| Capabilities { supports_conditional_breakpoints: Some(true), ..Capabilities::default() });
        let counted = hit.as_ref().map(|_| Capabilities { supports_hit_conditional_breakpoints: Some(true), ..Capabilities::default() });
        [kind, conditional, counted].into_iter().flatten()
    }

    fn watchpoint(&self) -> Option<Result<DataBreakpoint, Fault>> {
        let Spec { point: Point::Data { watch, access, .. }, condition, hit } = &self.spec else { return None };
        let resolved = self.data.clone().ok_or_else(|| Fault::Unwatched { watch: watch.clone() });
        Some(resolved.map(|data_id| DataBreakpoint { data_id, access_type: *access, condition: condition.clone(), hit_condition: hit.clone() }))
    }

    pub(super) fn hit_by(&self, index: usize, ids: &[i64]) -> bool { self.placements.get(&index).and_then(|placed| placed.id).is_some_and(|id| ids.contains(&id.cast_signed())) }

    fn placed(&self) -> Option<&Placement> { self.placements.values().max_by_key(|placed| placed.binding) }

    pub(super) fn binding(&self) -> (Binding, Option<u64>) {
        let placed = self.placed();
        let binding = if self.stops > 0 { Binding::Bound } else { placed.map_or(Binding::Pending, |held| held.binding) };
        let moved = placed.and_then(|held| held.line).filter(|bound| binding == Binding::Bound && self.at.as_ref().is_some_and(|at| at.line != *bound));
        (binding, moved)
    }

    pub(super) fn row(&self, outcome: Option<&str>) -> Row {
        let (kind, watched) = match &self.spec.point {
            Point::Source { .. } => (outcome.is_none().then_some("breakpoint"), [None, None]),
            Point::Function { .. } => (Some("function"), [None, None]),
            Point::Data { reference, access, .. } => (Some("data"), [Some(format!("ref {reference}")), access.as_ref().map(spelled)]),
        };
        let stopped = match self.stops {
            0 => None,
            1 => Some("stopped 1 time".to_owned()),
            stops => Some(format!("stopped {stops} times")),
        };
        let (binding, moved) = self.binding();
        let message = self.placed().filter(|placed| placed.binding == binding).and_then(|placed| placed.message.clone());
        let [condition, hit, log] = [("if", self.spec.condition.as_ref()), ("hit", self.spec.hit.as_ref()), ("log", self.log())].map(|(term, held)| held.map(|held| format!("{term} {held}")));
        let facts = iter::chain([moved.map(|line| format!("moved to line {line}")), stopped, message], watched).chain([condition, hit, log]);
        Row::new(iter::chain(outcome, kind).map(str::to_owned).chain([self.name()])).value(binding).facts(facts.flatten())
    }
}

impl Registry {
    pub(crate) async fn of(language: Language, specs: &[Spec], exceptions: Option<Vec<Catch>>) -> Result<Self, DerangError> {
        let read = stream::iter(specs).then(async |spec| {
            if let Point::Source { file, line: Line::Number { .. }, .. } = &spec.point
                && Utf8Path::new(file).is_absolute()
            {
                fs_err::tokio::metadata(file).await?;
            }
            Requested::of(language, spec.clone()).await
        });
        Ok(Self { requested: read.try_collect().await?, exceptions, .. })
    }

    pub(crate) async fn renewed(&self, language: Language) -> Result<Self, DerangError> {
        let specs = self.requested.iter().filter(|held| held.data.is_none()).map(|held| held.spec.clone()).collect_vec();
        Self::of(language, &specs, self.exceptions.clone()).await
    }

    pub(super) const fn cleared() -> Self { Self { requested: Vec::new(), exceptions: Some(Vec::new()), .. } }

    pub(crate) fn places(&self) -> Vec<Place> { self.requested.iter().filter_map(|held| held.at.as_ref()).map(|at| at.place.clone()).unique().collect() }

    pub(super) fn capabilities(&self) -> impl Iterator<Item = Capabilities> { self.requested.iter().flat_map(Requested::capabilities) }

    pub(crate) fn rebound(&self, before: &Self) -> Vec<Row> {
        let (data, kept): (Vec<_>, Vec<_>) = before.requested.iter().partition(|was| was.data.is_some());
        let changed = iter::zip(kept, &self.requested).filter(|(was, now)| was.at != now.at || was.binding() != now.binding());
        let rows = changed.map(|(was, now)| now.row(None).facts((was.at != now.at).then(|| format!("was {}", was.name()))));
        rows.chain(data.into_iter().map(|own| Row::new(["data".to_owned(), own.name()]).value("dropped with its process"))).collect()
    }

    pub(super) fn hit(&mut self, index: usize, ids: &[i64]) -> Option<Cause> {
        let reached = self.until.get(&index).is_some_and(|until| until.iter().any(|held| held.hit_by(index, ids)));
        let stopping = self.requested.iter_mut().filter(|held| held.hit_by(index, ids));
        stopping.fold(reached.then_some(Cause::Until), |cause, held| {
            held.stops = held.stops.saturating_add(1);
            cause.max(Some(Cause::Breakpoint))
        })
    }

    pub(super) fn changed(&mut self, index: usize, event: &BreakpointEvent) {
        let Some(id) = event.breakpoint.id else { return };
        let placed = iter::chain(&mut self.requested, self.until.entry(index).or_default()).filter(|held| held.placements.get(&index).is_some_and(|placed| placed.id == Some(id)));
        placed.for_each(|held| match event.reason {
            BreakpointEventReason::Removed => drop(held.placements.remove(&index)),
            _ => drop(held.placements.insert(index, event.breakpoint.clone().into())),
        });
    }

    fn merge(&mut self, removed: &[Requested], changed: &mut Self) -> Result<(), Fault> {
        let unmatched = removed.iter().find(|asked| !self.requested.iter().any(|held| held.matches(asked)));
        unmatched.map_or(Ok(()), |asked| Err(Fault::Absent { given: asked.name(), held: self.requested.iter().map(Requested::name).collect() }))?;
        let gone = self.requested.extract_if(.., |held| removed.iter().any(|asked| held.matches(asked)) || changed.requested.iter().any(|added| added.same(held)));
        let gone = gone.collect_vec();
        self.requested.extend_from_slice(&changed.requested);
        self.exceptions = changed.exceptions.clone().or_else(|| self.exceptions.take());
        changed.requested.extend(gone);
        Ok(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) async fn edit(session: &Arc<Core>, Edit { add, remove, exceptions, .. }: Edit) -> Result<Vec<Row>, DerangError> {
    let Selected { debuggee, index: active, .. } = inspection::current(session, None, false)?;
    let language = session.adapter.language;
    let mut asked = Registry::of(language, &add, exceptions).await?;
    let removed = stream::iter(remove).then(|point| Requested::of(language, Spec { point, condition: None, hit: None })).try_collect::<Vec<_>>().await?;
    asked.capabilities().try_for_each(|wanted| debuggee.needs(&wanted))?;
    debuggee.known(asked.exceptions.as_deref().unwrap_or_default())?;
    for Requested { spec, data, .. } in &mut asked.requested {
        let Point::Data { watch, reference, .. } = &spec.point else { continue };
        let resolving = DataBreakpointInfoArguments { variables_reference: Some(*reference), name: watch.clone(), frame_id: None, bytes: None, as_address: None, mode: None };
        let info = debuggee.connection.request::<requests::DataBreakpointInfo>(resolving).await?;
        *data = Some(info.data_id.ok_or_else(|| Fault::Unwatchable { watch: watch.clone(), reason: info.description })?);
    }
    let mut merged = Ok(());
    session.state.send_modify(|held| merged = held.registry.merge(&removed, &mut asked));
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
    let armed = armed(session, &debuggee, registry.exceptions.as_deref());
    let filters = debuggee.capabilities.exception_breakpoint_filters.iter().flatten().map(|declared| {
        let placed = caught.and_then(|held| held.get(&declared.filter));
        let catch = armed.iter().find(|own| own.filter == declared.filter);
        let value = match (catch, placed) {
            (None, _) => "unarmed".to_owned(),
            (Some(_), None) => "armed".to_owned(),
            (Some(_), Some(placed)) => placed.binding.to_string(),
        };
        let condition = catch.and_then(|own| own.condition.as_ref()).map(|held| format!("if {held}"));
        let facts = [condition, placed.and_then(|held| held.message.clone()), declared.condition_description.as_ref().filter(|_| catch.is_none()).map(|form| format!("condition as {form}"))];
        Row::new(["exception", declared.filter.as_str()]).value(value).facts(facts.into_iter().flatten())
    });
    let unset = registry.requested.is_empty().then(|| Row::new(["breakpoints"]).value("none"));
    Ok(registry.requested.iter().map(|held| held.row(None)).chain(unset).chain(filters).collect())
}

pub(super) async fn apply(session: &Core, index: usize, changed: Option<&Registry>, replacing: Option<&Registry>) -> Result<(), DerangError> {
    let debuggee = session.debuggee(index)?;
    let _ordered = debuggee.edits.lock().await;
    let unready = index < session.carrier() || debuggee.stage < Stage::Initialized || debuggee.connection.is_closed();
    if unready || (replacing.is_none() && session.read(|held| held.phase.ended())) {
        return Ok(());
    }
    let live = session.read(|held| held.registry.clone());
    let [every, sending] = [&live, replacing.unwrap_or(&live)].map(|registry| {
        let until = registry.until.get(&index).map_or_default(Vec::as_slice);
        registry.requested.iter().filter(|own| until.iter().all(|held| held.at != own.at)).chain(until).collect_vec()
    });
    let groups = changed.map_or(every, |update| update.requested.iter().collect()).into_iter().unique_by(|own| own.group());
    for group in groups {
        let sent = sending.iter().copied().filter(|own| own.group() == group.group()).collect_vec();
        let placed = match &group.spec.point {
            Point::Source { file, .. } => {
                let breakpoints = sent.iter().filter_map(|own| {
                    let Spec { condition, hit, .. } = own.spec.clone();
                    own.at.as_ref().map(|at| SourceBreakpoint { line: at.line, column: at.column, condition, hit_condition: hit, log_message: own.log().cloned(), mode: None })
                });
                let source = Place::of(session.adapter.language, file)?.source();
                let asked = SetBreakpointsArguments { source, breakpoints: Some(breakpoints.collect()), lines: None, source_modified: Some(false) };
                debuggee.connection.request::<requests::SetBreakpoints>(asked).await?.breakpoints.into_iter().map(Placement::from).collect_vec()
            }
            Point::Function { .. } if debuggee.capabilities.supports_function_breakpoints == Some(true) => {
                let breakpoints = sent.iter().map(|own| FunctionBreakpoint { name: own.name(), condition: own.spec.condition.clone(), hit_condition: own.spec.hit.clone() }).collect();
                let asked = SetFunctionBreakpointsArguments { breakpoints };
                debuggee.connection.request::<requests::SetFunctionBreakpoints>(asked).await?.breakpoints.into_iter().map(Placement::from).collect()
            }
            Point::Data { .. } if debuggee.capabilities.supports_data_breakpoints == Some(true) => {
                let asked = SetDataBreakpointsArguments { breakpoints: sent.iter().filter_map(|own| own.watchpoint()).collect::<Result<_, _>>()? };
                debuggee.connection.request::<requests::SetDataBreakpoints>(asked).await?.breakpoints.into_iter().map(Placement::from).collect()
            }
            Point::Function { .. } | Point::Data { .. } => continue,
        };
        session.state.send_modify(|held| {
            let Registry { requested, until, .. } = &mut held.registry;
            for own in iter::chain(requested, until.entry(index).or_default()).filter(|own| own.group() == group.group()) {
                let answer = iter::zip(&sent, &placed).find(|(request, _)| request.at == own.at && request.spec == own.spec);
                own.placements.remove(&index);
                own.placements.extend(answer.map(|(_, placement)| (index, placement.clone())));
            }
        });
    }
    let declared = debuggee.capabilities.exception_breakpoint_filters.as_ref().is_some_and(|filters| !filters.is_empty());
    if declared && changed.is_none_or(|update| update.exceptions.is_some()) {
        let stated = replacing.unwrap_or(&live).exceptions.as_deref();
        let (plain, conditioned): (Vec<_>, Vec<_>) = armed(session, &debuggee, stated).into_iter().partition(|own| own.condition.is_none());
        let filters = plain.iter().map(|own| own.filter.clone()).collect();
        let (filter_options, exception_options) = match (conditioned.is_empty(), debuggee.capabilities.supports_exception_filter_options) {
            (true, _) => (None, None),
            (false, Some(true)) => (Some(conditioned.iter().map(|own| ExceptionFilterOptions { filter_id: own.filter.clone(), condition: own.condition.clone(), mode: None }).collect()), None),
            (false, Some(false) | None) => (None, Some(iter::chain(&plain, &conditioned).map(ExceptionOptions::try_from).collect::<Result<_, _>>()?)),
        };
        let asked = SetExceptionBreakpointsArguments { filters, filter_options, exception_options };
        let answers = debuggee.connection.request::<requests::SetExceptionBreakpoints>(asked).await?.breakpoints.unwrap_or_default();
        let caught = iter::zip(iter::chain(plain, conditioned).map(|own| own.filter), answers.into_iter().map(Placement::from)).collect::<BTreeMap<_, _>>();
        session.state.send_modify(|held| held.registry.caught.extend([(index, caught)]));
    }
    Ok(())
}

pub(super) async fn until(session: &Arc<Core>, index: usize, Location { file, line }: &Location) -> Result<DropGuard<Registry, impl FnOnce(Registry)>, DerangError> {
    let point = Point::Source { file: file.clone(), line: Line::Number { line: *line, column: None }, log: None };
    let asked = Requested::of(session.adapter.language, Spec { point, condition: None, hit: None }).await?;
    let mut armed = Registry { requested: vec![asked], .. };
    session.state.send_modify(|held| {
        let until = held.registry.until.entry(index).or_default();
        armed.requested.retain(|own| !iter::chain(&held.registry.requested, &*until).any(|set| set.at == own.at && set.capabilities().next().is_none()));
        until.extend_from_slice(&armed.requested);
    });
    let owner = Arc::clone(session);
    let guard = DropGuard::new(armed, move |left| {
        drop(session.tracker.spawn(async move { forget(&owner, index, &left).await.unwrap_or_else(|error| owner.note(format_args!("run-until breakpoint unremoved: {}", Report::new(error)))) }));
    });
    apply(session, index, Some(&guard), None).await?;
    Ok(guard)
}

pub(super) async fn forget(session: &Core, index: usize, armed: &Registry) -> Result<(), DerangError> {
    session.state.send_modify(|held| held.registry.until.entry(index).or_default().retain(|until| armed.requested.iter().all(|own| own.at != until.at)));
    apply(session, index, Some(armed), None).await
}

fn armed(session: &Core, debuggee: &Debuggee, stated: Option<&[Catch]>) -> Vec<Catch> {
    let declared = debuggee.capabilities.exception_breakpoint_filters.iter().flatten();
    let defaults = || declared.filter(|filter| session.adapter.language.arms(&session.start.target, filter)).map(|filter| Catch { filter: filter.filter.clone(), condition: None }).collect();
    stated.map_or_else(defaults, <[Catch]>::to_vec)
}
