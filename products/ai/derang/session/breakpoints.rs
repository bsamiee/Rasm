use core::{fmt, iter, mem};
use std::collections::BTreeMap;
use std::error::Report;
use std::sync::Arc;

use camino::Utf8Path;
use dap_types::{
    Breakpoint, BreakpointEvent, BreakpointEventReason, BreakpointReason, DataBreakpoint, DataBreakpointAccessType, DataBreakpointInfoArguments, ExceptionFilterOptions, FunctionBreakpoint,
    SetBreakpointsArguments, SetDataBreakpointsArguments, SetExceptionBreakpointsArguments, SetFunctionBreakpointsArguments, SourceBreakpoint, requests,
};
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use rasm_mcp::Row;

use super::{Capability, Core, NAME, Place, Program, inspection, spelled};
use crate::adapter::{Feature, Language};
use crate::tools::{Catch, Edit, Line, Point, Spec, Start};
use crate::{DerangError, Retry};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display)]
pub(super) enum Anchor {
    #[display("{_0}:{_1}")]
    Line(Place, u32),
    Function(String),
    #[display("{watch}")]
    Data {
        watch: String,
        reference: Option<u64>,
        frame: Option<usize>,
        access: Option<DataBreakpointAccessType>,
    },
}

#[derive(Debug, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub(super) enum Binding {
    Pending,
    #[display("bound{}", fmt::from_fn(|formatter| moved.map_or(Ok(()), |line| write!(formatter, ", moved to line {line}"))))]
    Bound {
        moved: Option<u64>,
    },
    Failed,
}

#[derive(Debug, Clone)]
pub(super) struct Requested {
    pub(super) anchor: Anchor,
    condition: Option<String> = None,
    hit: Option<String> = None,
    pub(super) log: Option<String> = None,
    pub(super) stops: u64 = 0,
    bindings: BTreeMap<usize, Breakpoint> = BTreeMap::new(),
}

#[derive(Debug, Clone, Default)]
pub(crate) struct Registry {
    pub(super) requested: Vec<Requested>,
    pub(super) exceptions: Option<Vec<Catch>>,
}

#[derive(Debug, Clone)]
pub(super) struct Changes {
    pub(super) places: Arc<[Place]>,
    pub(super) functions: bool = false,
    pub(super) data: bool = false,
    pub(super) exceptions: bool = false,
}

#[derive(Debug)]
pub(super) struct Temporary {
    pub(super) program: usize,
    pub(super) place: Place,
    line: u32,
    previous: Option<Requested>,
}

impl Anchor {
    fn of(language: Language, point: &Point) -> Result<Self, DerangError> {
        let matched = |file: &Utf8Path, wanted: &str, near: Option<u32>| -> Result<u32, DerangError> {
            let source = fs_err::read_to_string(file)?;
            let (exact, partial): (Vec<_>, Vec<_>) = iter::zip(1_u32.., source.lines().map(str::trim))
                .filter(|(_, line)| line.contains(wanted))
                .partition_map(|(number, line)| if line == wanted { Either::Left(number) } else { Either::Right(number) });
            let found = if exact.is_empty() { partial } else { exact };
            match (found.as_slice(), near) {
                ([only], _) => Ok(*only),
                ([first, _, ..], Some(near)) => Ok(found.iter().copied().min_by_key(|line| line.abs_diff(near)).unwrap_or(*first)),
                ([], _) | ([_, _, ..], None) => Err(Retry::Statement { statement: wanted.to_owned(), file: file.to_owned(), lines: found }.into()),
            }
        };
        match point {
            Point::Source { file, line, log: _ } => {
                let place = Place::of(language, file)?;
                let line = match (&place, line) {
                    (Place::File(_) | Place::Named(_), Line::Number { line }) => *line,
                    (Place::File(path), Line::Statement { statement, near }) => matched(path, statement.trim(), *near)?,
                    (Place::Named(name), Line::Statement { statement: _, near: _ }) => return Err(Retry::Named { name: name.clone() }.into()),
                };
                Ok(Self::Line(place, line))
            }
            Point::Function { function } => Ok(Self::Function(function.clone())),
            Point::Data { watch, reference, frame, access } => Ok(Self::Data { watch: watch.clone(), reference: *reference, frame: *frame, access: *access }),
        }
    }
}

impl Requested {
    fn of(language: Language, Spec { point, condition, hit }: &Spec) -> Result<Self, DerangError> {
        let log = match point {
            Point::Source { file: _, line: _, log } => log.clone(),
            Point::Function { function: _ } | Point::Data { watch: _, reference: _, frame: _, access: _ } => None,
        };
        Ok(Self { anchor: Anchor::of(language, point)?, condition: condition.clone(), hit: hit.clone(), log, .. })
    }

    pub(super) const fn line(&self) -> Option<(&Place, u32)> {
        match &self.anchor {
            Anchor::Line(place, line) => Some((place, *line)),
            Anchor::Function(_) | Anchor::Data { watch: _, reference: _, frame: _, access: _ } => None,
        }
    }

    fn capabilities(&self) -> impl Iterator<Item = Capability> {
        let kind = match &self.anchor {
            Anchor::Line(_, _) => None,
            Anchor::Function(_) => Some(Capability::FunctionBreakpoints),
            Anchor::Data { watch: _, reference: _, frame: _, access: _ } => Some(Capability::DataBreakpoints),
        };
        let stated = [(self.condition.is_some(), Capability::Conditions), (self.hit.is_some(), Capability::HitCounts), (self.log.is_some(), Capability::Logpoints)];
        iter::chain(kind, stated.into_iter().filter_map(|(wanted, capability)| wanted.then_some(capability)))
    }

    pub(super) fn binding(&self) -> (Binding, Option<&str>) {
        let best = self.bindings.values().max_by_key(|answer| (answer.verified, answer.reason != Some(BreakpointReason::Failed)));
        match best {
            Some(answer) if answer.verified => {
                let moved = answer.line.filter(|bound| self.line().is_some_and(|(_, line)| u64::from(line) != *bound));
                (Binding::Bound { moved }, answer.message.as_deref())
            }
            Some(answer) if answer.reason == Some(BreakpointReason::Failed) => (Binding::Failed, answer.message.as_deref()),
            Some(answer) => (Binding::Pending, answer.message.as_deref()),
            None => (Binding::Pending, None),
        }
    }

    pub(super) fn row(&self, label: &str) -> Row {
        let (kind, access) = match &self.anchor {
            Anchor::Line(_, _) => (label, None),
            Anchor::Function(_) => ("function", None),
            Anchor::Data { watch: _, reference: _, frame: _, access } => ("data", access.as_ref().and_then(spelled)),
        };
        let conditions = [self.condition.as_ref().map(|held| format!("if {held}")), self.hit.as_ref().map(|held| format!("hit {held}")), self.log.as_ref().map(|held| format!("log {held}"))];
        let (binding, message) = self.binding();
        let facts = iter::chain((self.stops > 0).then(|| format!("stopped {} times", self.stops)), message.map(str::to_owned)).chain(access).chain(conditions.into_iter().flatten());
        Row::new([kind.to_owned(), self.anchor.to_string()]).value(binding).facts(facts)
    }
}

impl Registry {
    pub(crate) fn of<T>(start: &Start<T>) -> Result<Self, DerangError> {
        let requested = start.breakpoints.iter().map(|spec| Requested::of(start.language, spec)).collect::<Result<Vec<_>, _>>()?;
        Ok(Self { requested, exceptions: start.exceptions.clone() })
    }

    #[must_use]
    pub(crate) fn reset(mut self) -> Self {
        self.requested.iter_mut().for_each(|requested| requested.bindings.clear());
        self
    }

    pub(super) const fn cleared() -> Self { Self { requested: Vec::new(), exceptions: Some(Vec::new()) } }

    pub(crate) fn places(&self) -> Vec<Place> { self.requested.iter().filter_map(Requested::line).map(|(place, _)| place.clone()).unique().collect() }

    pub(super) fn capabilities(&self) -> impl Iterator<Item = Capability> { self.requested.iter().flat_map(Requested::capabilities) }

    pub(super) fn stopped(&mut self, index: usize, hit: &[i64]) {
        self.requested.iter_mut().filter_map(|requested| requested.bindings.get_mut(&index).map(|answer| (answer, &mut requested.stops))).for_each(|(answer, stops)| {
            if answer.id.and_then(|id| i64::try_from(id).ok()).is_some_and(|id| hit.contains(&id)) {
                answer.verified = true;
                *stops = stops.saturating_add(1);
            }
        });
    }

    pub(super) fn changed(&mut self, index: usize, event: &BreakpointEvent) {
        let Some(id) = event.breakpoint.id else { return };
        let matching = self.requested.iter_mut().filter(|requested| requested.bindings.get(&index).is_some_and(|answer| answer.id == Some(id)));
        matching.for_each(|requested| match event.reason {
            BreakpointEventReason::Removed => drop(requested.bindings.remove(&index)),
            _ => drop(requested.bindings.insert(index, event.breakpoint.clone())),
        });
    }

    #[must_use]
    fn edited(mut self, clear: bool, removed: &[Anchor], added: Vec<Requested>, exceptions: Option<Vec<Catch>>) -> Self {
        self.requested.retain(|held| !clear && !removed.contains(&held.anchor) && !added.iter().any(|new| new.anchor == held.anchor));
        self.requested.extend(added);
        Self { exceptions: exceptions.or(self.exceptions), ..self }
    }

    fn bound<'requested>(&mut self, index: usize, requested: impl Iterator<Item = &'requested Requested>, answers: Vec<Breakpoint>) {
        iter::zip(requested, answers).for_each(|(request, answer)| {
            let matching = self.requested.iter_mut().find(|held| held.anchor == request.anchor && held.condition == request.condition && held.hit == request.hit && held.log == request.log);
            if let Some(held) = matching {
                held.bindings.insert(index, answer);
            }
        });
    }

    pub(super) fn temporary(&mut self, program: usize, place: Place, line: u32) -> Option<Temporary> {
        let anchor = Anchor::Line(place.clone(), line);
        let previous = match self.requested.iter_mut().find(|held| held.anchor == anchor) {
            Some(held) if held.condition.is_none() && held.hit.is_none() && held.log.is_none() => return None,
            Some(held) => Some(mem::replace(held, Requested { anchor, .. })),
            None => {
                self.requested.push(Requested { anchor, .. });
                None
            }
        };
        Some(Temporary { program, place, line, previous })
    }

    fn forgotten(&mut self, Temporary { program: _, place, line, previous }: Temporary) {
        self.requested.retain(|held| held.line() != Some((&place, line)));
        self.requested.extend(previous);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) async fn edit(session: &Arc<Core>, Edit { session: _, add, remove, exceptions, clear }: Edit) -> Result<Vec<Row>, DerangError> {
    let (program, active, _) = inspection::current(session, None)?;
    let language = session.adapter.language;
    let added = add.iter().map(|spec| Requested::of(language, spec)).collect::<Result<Vec<_>, _>>()?;
    let removed = remove.iter().map(|point| Anchor::of(language, point)).collect::<Result<Vec<_>, _>>()?;
    program.needs(added.iter().flat_map(Requested::capabilities))?;
    program.known(exceptions.as_deref().unwrap_or_default())?;
    let (changes, followers) = {
        let state = session.state.borrow();
        let affected = state.registry.requested.iter().filter(|held| clear || removed.contains(&held.anchor)).chain(&added).collect_vec();
        let places = affected.iter().filter_map(|held| held.line().map(|(place, _)| place.clone())).unique().collect();
        let functions = affected.iter().any(|held| matches!(held.anchor, Anchor::Function(_)));
        let data = affected.iter().any(|held| matches!(held.anchor, Anchor::Data { watch: _, reference: _, frame: _, access: _ }));
        let delegated = language.profile().has(Feature::Delegated);
        let followers = state
            .programs
            .iter()
            .enumerate()
            .filter(|(index, follower)| *index != active && (*index > 0 || !delegated) && follower.initialized && !follower.connection.is_closed())
            .map(|(index, _)| index)
            .collect_vec();
        (Changes { places, functions, data, exceptions: exceptions.is_some() }, followers)
    };
    let queue = |index: usize| {
        let (owner, update) = (Arc::clone(session), changes.clone());
        session.tracker.spawn(async move {
            if let Some(Err(error)) = owner.quit.run_until_cancelled(apply(&owner, index, update, None)).await {
                owner.record(Some(NAME), false, &format!("program {index} breakpoint update failed: {}\n", Report::new(error)));
            }
        });
    };
    if !changes.places.is_empty() || changes.functions || changes.data || changes.exceptions {
        session.state.send_modify(|held| held.registry = mem::take(&mut held.registry).edited(clear, &removed, added, exceptions));
        for index in followers {
            queue(index);
        }
        apply(session, active, changes, None).await?;
    }
    let registry = session.state().registry;
    let armed =
        armed(session, &program, registry.exceptions.as_deref()).into_iter().map(|held| held.condition.map_or_else(|| held.filter.clone(), |condition| format!("{} if {condition}", held.filter)));
    let lists =
        [("exceptions", armed.collect_vec()), ("filters", program.filters())].into_iter().filter(|(_, listed)| !listed.is_empty()).map(|(label, listed)| Row::new([label]).value(listed.join(", ")));
    let none = registry.requested.is_empty().then(|| Row::new(["breakpoints"]).value("none"));
    Ok(registry.requested.iter().map(|held| held.row("breakpoint")).chain(none).chain(lists).collect())
}

pub(super) async fn apply(session: &Core, index: usize, Changes { places, functions, data, exceptions }: Changes, replacing: Option<&Registry>) -> Result<(), DerangError> {
    if index == 0 && session.adapter.language.profile().has(Feature::Delegated) {
        return Ok(());
    }
    let program = session.program(index)?;
    let _ordered = program.edits.lock().await;
    if program.connection.is_closed() {
        return Ok(());
    }
    let registry = replacing.cloned().unwrap_or_else(|| session.state.borrow().registry.clone());
    for place in &*places {
        let at = |requested: &Requested| requested.line().filter(|(held, _)| *held == place).map(|(_, line)| line);
        let breakpoints = registry.requested.iter().filter_map(|requested| {
            Some(SourceBreakpoint {
                line: u64::from(at(requested)?),
                column: None,
                condition: requested.condition.clone(),
                hit_condition: requested.hit.clone(),
                log_message: requested.log.clone(),
                mode: None,
            })
        });
        let asked = SetBreakpointsArguments { source: place.source(), breakpoints: Some(breakpoints.collect()), lines: None, source_modified: Some(false) };
        let answers = program.connection.request::<requests::SetBreakpoints>(asked).await?.breakpoints;
        session.state.send_modify(|held| held.registry.bound(index, registry.requested.iter().filter(|requested| at(requested).is_some()), answers));
    }
    if functions && program.can(Capability::FunctionBreakpoints) {
        let named = registry.requested.iter().filter_map(|requested| match &requested.anchor {
            Anchor::Function(name) => Some((requested, FunctionBreakpoint { name: name.clone(), condition: requested.condition.clone(), hit_condition: requested.hit.clone() })),
            Anchor::Line(_, _) | Anchor::Data { watch: _, reference: _, frame: _, access: _ } => None,
        });
        let (requested, breakpoints): (Vec<_>, Vec<_>) = named.unzip();
        let answers = program.connection.request::<requests::SetFunctionBreakpoints>(SetFunctionBreakpointsArguments { breakpoints }).await?.breakpoints;
        session.state.send_modify(|held| held.registry.bound(index, requested.into_iter(), answers));
    }
    if data && program.can(Capability::DataBreakpoints) {
        let thread = session.state.borrow().phase.stopped().filter(|stop| stop.program == index).and_then(|stop| stop.event.thread_id);
        let watched = registry.requested.iter().filter_map(|requested| match &requested.anchor {
            Anchor::Data { watch, reference, frame, access } => Some((requested, watch, *reference, *frame, *access)),
            Anchor::Line(_, _) | Anchor::Function(_) => None,
        });
        let resolved = stream::iter(watched).then(async |(requested, watch, reference, frame, access)| {
            let frame_id = OptionFuture::from(frame.map(|frame| program.frame(thread, frame))).await.transpose()?.map(|held| held.id);
            let asked = DataBreakpointInfoArguments { variables_reference: reference, name: watch.clone(), frame_id, bytes: None, as_address: None, mode: None };
            let info = program.connection.request::<requests::DataBreakpointInfo>(asked).await?;
            let held = match info.data_id {
                Some(data_id) => Either::Left(DataBreakpoint { data_id, access_type: access, condition: requested.condition.clone(), hit_condition: requested.hit.clone() }),
                None => Either::Right(Breakpoint {
                    id: None,
                    verified: false,
                    message: Some(info.description),
                    source: None,
                    line: None,
                    column: None,
                    end_line: None,
                    end_column: None,
                    instruction_reference: None,
                    offset: None,
                    reason: Some(BreakpointReason::Failed),
                }),
            };
            Ok::<_, DerangError>((requested, held))
        });
        let (armed, refused): (Vec<_>, Vec<_>) = resolved.try_collect::<Vec<_>>().await?.into_iter().partition_map(|(requested, held)| match held {
            Either::Left(breakpoint) => Either::Left((requested, breakpoint)),
            Either::Right(answer) => Either::Right((requested, answer)),
        });
        let (watching, breakpoints): (Vec<_>, Vec<_>) = armed.into_iter().unzip();
        let answers = program.connection.request::<requests::SetDataBreakpoints>(SetDataBreakpointsArguments { breakpoints }).await?.breakpoints;
        let (unwatched, refusals): (Vec<_>, Vec<_>) = refused.into_iter().unzip();
        session.state.send_modify(|held| {
            held.registry.bound(index, watching.into_iter(), answers);
            held.registry.bound(index, unwatched.into_iter(), refusals);
        });
    }
    if exceptions && program.capabilities.exception_breakpoint_filters.as_ref().is_some_and(|filters| !filters.is_empty()) {
        let (filters, options): (Vec<_>, Vec<_>) = armed(session, &program, registry.exceptions.as_deref()).into_iter().partition_map(|Catch { filter, condition }| match condition {
            None => Either::Left(filter),
            Some(condition) => Either::Right(ExceptionFilterOptions { filter_id: filter, condition: Some(condition), mode: None }),
        });
        let asked = SetExceptionBreakpointsArguments { filters, filter_options: (!options.is_empty()).then_some(options), exception_options: None };
        program.connection.request::<requests::SetExceptionBreakpoints>(asked).await?;
    }
    Ok(())
}

pub(super) async fn forget(session: &Core, temporary: Temporary) -> Result<(), DerangError> {
    let (program, place) = (temporary.program, temporary.place.clone());
    session.state.send_modify(|held| held.registry.forgotten(temporary));
    if session.state.borrow().phase.ended() {
        return Ok(());
    }
    apply(session, program, Changes { places: Arc::from([place]), .. }, None).await
}

fn armed(session: &Core, program: &Program, stated: Option<&[Catch]>) -> Vec<Catch> {
    let declared = program.capabilities.exception_breakpoint_filters.iter().flatten();
    let defaults = || declared.filter(|filter| session.adapter.language.arms(&session.start.target, filter)).map(|filter| Catch { filter: filter.filter.clone(), condition: None }).collect();
    stated.map_or_else(defaults, <[Catch]>::to_vec)
}
