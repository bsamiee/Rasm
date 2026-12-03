use core::mem::DropGuard;
use core::time::Duration;
use core::{future, iter};
use std::collections::BTreeMap;
use std::error::Report;
use std::sync::Arc;

use camino::Utf8Path;
use dap_types::{
    ContinueArguments, ExceptionInfoArguments, GotoArguments, GotoTargetsArguments, NextArguments, PauseArguments, RestartFrameArguments, Source, SourcePresentationHint, StackFrame,
    StackFramePresentationHint, StepInArguments, StepInTargetsArguments, StepOutArguments, StoppedEventReason, requests,
};
use futures::StreamExt as _;
use futures::future::OptionFuture;
use itertools::Itertools as _;
use rasm_mcp::{Call, Progress, Row};
use tokio::time;
use tokio_stream::wrappers::IntervalStream;
use tokio_util::sync::CancellationToken;

use super::breakpoints::{self, Binding, Changes};
use super::inspection::{self, Thrown, module, thrown_rows, variable};
use super::{Capability, Core, NAME, Phase, Place, Seen, State, Stop, Visited};
use crate::adapter::GRACE;
use crate::tools::{Action, Derang, Location, Read, Resume, Subject};
use crate::{DerangError, Retry};

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHOWN_FRAMES: usize = 5;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ANSWERS]

pub(crate) async fn settle(session: &Core, after: Option<u64>, limit: Duration, progress: &Progress, cancelled: &CancellationToken) -> Phase {
    let ready = |held: &State| match (&held.phase, after) {
        (Phase::Stopped(stop), Some(after)) => stop.sequence > after,
        (Phase::Stopped(_) | Phase::Exited { code: _ } | Phase::Failed(_) | Phase::Detached, _) => true,
        (Phase::Starting | Phase::Running, _) => false,
    };
    let (mut states, began, total) = (session.state.subscribe(), time::Instant::now(), Some(limit.as_secs_f64()));
    let reported = IntervalStream::new(time::interval(Duration::from_secs(1))).for_each(|_| {
        progress.report(began.elapsed().as_secs_f64(), total, session.state.borrow().progress.clone());
        future::ready(())
    });
    tokio::select! {
        _ = time::timeout(limit, states.wait_for(ready)) => {},
        () = reported => {},
        () = cancelled.cancelled() => {},
    }
    session.state.borrow().phase.clone()
}

pub(crate) async fn snapshot(session: &Core) -> Vec<Row> {
    const SHOWN_LOCALS: usize = 60;
    let held = session.state();
    let stopped = async |stop: &Stop| -> (Vec<Row>, Option<Visited>) {
        let seen = &held.seen;
        let Some(program) = held.programs.get(stop.program) else { return (Vec::new(), seen.previous.clone()) };
        let thrown = stop.event.thread_id.filter(|_| stop.event.reason == StoppedEventReason::Exception && program.capabilities.supports_exception_info_request.unwrap_or_default());
        let read = async {
            let (frames, total) = program.frames(stop.event.thread_id, 0, None).await?;
            let focus = frames.iter().position(|frame| !external(frame)).unwrap_or_default();
            let scopes = OptionFuture::from(frames.get(focus).map(|frame| inspection::scopes(session, stop.program, program, frame.id))).await.transpose()?.unwrap_or_default();
            let reference = scopes.into_iter().find(|scope| !scope.expensive).map(|scope| scope.variables_reference).filter(|reference| *reference > 0);
            let locals = OptionFuture::from(reference.map(|reference| inspection::variables(session, stop.program, program, reference, None, None))).await.transpose()?.unwrap_or_default();
            let exception = OptionFuture::from(thrown.map(|thread_id| program.connection.request::<Thrown>(ExceptionInfoArguments { thread_id }))).await.transpose()?;
            Ok::<_, DerangError>((frames, total, focus, locals, exception))
        };
        let (frames, total, focus, locals, exception) = match read.await {
            Ok(read) => read,
            Err(error) => return (vec![Row::new(["stop"]).value("unread").facts([Report::new(error)])], seen.previous.clone()),
        };
        let unsourced = frames.first().filter(|frame| frame.source.as_ref().is_none_or(|source| source.path.is_none())).and_then(|frame| frame.module_id.as_ref());
        let loaded = unsourced.and_then(|id| held.modules.iter().find(|module| &module.id == id)).map(module);
        let visited = frames.get(focus).map(|frame| Visited { name: frame.name.clone(), path: frame.source.as_ref().and_then(|source| source.path.clone()), locals: locals.clone() });
        let repeated = seen.previous.as_ref().filter(|previous| visited.as_ref().is_some_and(|now| (&now.name, &now.path) == (&previous.name, &previous.path)));
        let changed = repeated.map(|previous| {
            let [earlier, later] = [previous.locals.as_slice(), locals.as_slice()].map(|listed| listed.iter().map(|value| (value.name.as_str(), value.value.as_str())).collect::<BTreeMap<_, _>>());
            let changed = earlier.keys().merge(later.keys()).dedup().filter_map(|name| match (earlier.get(name), later.get(name)) {
                (Some(was), Some(now)) if was == now => None,
                (was, now) => Some(Row::new(["changed", name]).value(format!("{} -> {}", was.unwrap_or(&"(none)"), now.unwrap_or(&"(gone)")))),
            });
            let changed = changed.collect_vec();
            let none = changed.is_empty().then(|| Row::new(["changed"]).value("none"));
            changed.into_iter().chain(none).collect_vec()
        });
        let values = changed.unwrap_or_else(|| locals.iter().take(SHOWN_LOCALS).map(|value| variable("local", value).cut(2)).collect());
        let scopes = || Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Scopes { .. }, .. });
        let more = locals.len().checked_sub(SHOWN_LOCALS).filter(|more| *more > 0).map(|more| Row { call: Some(scopes()), ..Row::new(["locals"]).value(format!("{more} more")) });
        let rows = exception.iter().flat_map(thrown_rows).chain(framed(session, &frames, total, 0, SHOWN_FRAMES)).chain(loaded).chain(values).chain(more).collect();
        (rows, visited)
    };
    let (stop, previous) = match held.phase.stopped() {
        Some(stop) => stopped(stop).await,
        None => (Vec::new(), held.seen.previous.clone()),
    };
    let exited = held.registry.requested.iter().filter(|requested| matches!(held.phase, Phase::Exited { code: _ }) && !requested.until && requested.stops == 0);
    let unhit = exited.filter_map(|requested| match (requested.binding().0, requested.log()) {
        (Binding::Bound { moved: _ }, Some(_)) => None,
        (Binding::Bound { moved: _ }, None) => Some(requested.row(Some("unhit"))),
        (Binding::Pending | Binding::Failed, _) => Some(requested.row(Some("unbound"))),
    });
    let children = held.programs.iter().enumerate().skip(1).map(|(index, program)| Row::new(["child".to_owned(), index.to_string()]).value(&program.name));
    let (output, next) = output(session, held.seen.output, Row::new(["output"]));
    session.state.send_modify(|state| state.seen = Seen { stop: held.stops, output: next, ended: held.phase.ended(), previous });
    iter::once(held.phase.row(session.id)).chain(stop).chain(unhit).chain(children).chain(output).collect()
}

pub(crate) fn notices(session: &Core) -> Vec<Row> {
    let (held, labels) = (session.state(), vec!["session".to_owned(), session.id.to_string()]);
    let fresh = held.phase.stopped().map_or_else(|| held.phase.ended() && !held.seen.ended, |stop| stop.sequence > held.seen.stop);
    let read = || Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Frames { .. }, .. });
    let phase = fresh.then(|| Row { head: labels.clone(), call: held.phase.stopped().map(|_| read()), ..held.phase.row(session.id) });
    let (output, next) = output(session, held.seen.output, Row { head: labels, ..Row::default() });
    session.state.send_modify(|state| state.seen = Seen { stop: held.stops, output: next, ended: held.phase.ended(), ..held.seen.clone() });
    phase.into_iter().chain(output).collect()
}

pub(super) fn framed(session: &Core, frames: &[StackFrame], total: Option<u64>, start: u64, shown: usize) -> Vec<Row> {
    let row = |position: usize, index: u64, frame: &StackFrame| {
        let at = frame.source.as_ref().and_then(|source| source.path.as_deref()).map(|path| format!("{path}:{}", frame.line));
        Row { cut: (position >= SHOWN_FRAMES).then_some(1), ..Row::new(["frame".to_owned(), index.to_string()]).value(&frame.name).facts(at) }
    };
    let runs = iter::zip(start.., frames.iter().take(shown)).enumerate().chunk_by(|(_, (_, frame))| external(frame));
    let rows = runs.into_iter().flat_map(|(hidden, run)| match (hidden, run.collect_vec().as_slice()) {
        (true, [(_, (first, _)), .., (_, (last, _))]) => vec![Row::new(["frames".to_owned(), format!("{first}-{last}")]).value("external, no source")],
        (true, listed @ ([] | [_])) | (false, listed) => listed.iter().map(|(position, (index, frame))| row(*position, *index, frame)).collect(),
    });
    let end = start.saturating_add(frames.len().min(shown).saturating_cast());
    let more = total.unwrap_or_else(|| start.saturating_add(frames.len().saturating_cast())).checked_sub(end).filter(|more| *more > 0);
    let later = |count: u64| Row {
        call: Some(Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Frames { start: Some(end), .. }, .. })),
        ..Row::new(["frames"]).value(format!("{count} more"))
    };
    rows.chain(more.map(later)).collect()
}

fn output(session: &Core, since: u64, hidden: Row) -> (Vec<Row>, u64) {
    const SHOWN_LINES: usize = 40;
    let printed = session.printed(since, false);
    let runs = printed.lines.into_iter().dedup_with_count().collect_vec();
    let skipped = runs.len().saturating_sub(SHOWN_LINES);
    let read = || Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Output { since }, .. });
    let earlier = (skipped > 0).then(|| Row { call: Some(read()), ..hidden.value(format!("{skipped} earlier output lines")) });
    let shown = runs.into_iter().skip(skipped).map(|(times, line)| Row::new(["output"]).value(line).facts((times > 1).then(|| format!("{times} times"))).cut(0));
    (earlier.into_iter().chain(shown).collect(), printed.next)
}

fn external(frame: &StackFrame) -> bool {
    let hinted = frame.presentation_hint.is_some_and(|hint| matches!(hint, StackFramePresentationHint::Subtle | StackFramePresentationHint::Label));
    let readable = |source: &Source| source.source_reference.is_some_and(|reference| reference > 0) || source.path.as_deref().is_some_and(|path| Utf8Path::new(path).is_file());
    hinted || frame.source.as_ref().is_none_or(|source| source.presentation_hint == Some(SourcePresentationHint::Deemphasize) || !readable(source))
}

// --- [EXECUTION]

pub(crate) async fn resume(
    session: &Arc<Core>,
    Resume { action, session: _, thread, program, wait_seconds }: Resume,
    progress: &Progress,
    cancelled: &CancellationToken,
) -> Result<Vec<Row>, DerangError> {
    let after = session.stops();
    let (program, index, stopped) = inspection::current(session, program)?;
    let limit = match action {
        Action::Pause => GRACE,
        Action::Wait | Action::Continue | Action::Next | Action::StepIn { into: _ } | Action::StepOut | Action::Until(_) | Action::Goto(_) | Action::RestartFrame { frame: _ } =>
            Duration::from_secs(wait_seconds),
    };
    let until = match &action {
        Action::Until(location) => {
            let place = Place::of(session.adapter.language, &location.file)?;
            let mut until = None;
            session.state.send_if_modified(|held| {
                until = held.registry.temporary(index, place, location);
                until.is_some()
            });
            until
        }
        Action::Wait | Action::Continue | Action::Next | Action::StepIn { into: _ } | Action::StepOut | Action::Pause | Action::Goto(_) | Action::RestartFrame { frame: _ } => None,
    };
    let temporary = until.map(|armed| {
        let owner = Arc::clone(session);
        DropGuard::new(armed, move |held| {
            drop(session.tracker.spawn(async move {
                breakpoints::forget(&owner, held).await.unwrap_or_else(|error| owner.record(Some(NAME), false, &format!("run-until breakpoint unremoved: {}\n", Report::new(error))));
            }));
        })
    });
    if let Some(armed) = &temporary {
        breakpoints::apply(session, index, Changes { places: Arc::from([armed.place.clone()]), .. }, None).await?;
    }
    let connection = &program.connection;
    let resumed = match (&action, stopped.map(|held| thread.unwrap_or(held))) {
        (Action::Continue | Action::Next | Action::StepIn { into: _ } | Action::StepOut | Action::Goto(_) | Action::RestartFrame { frame: _ }, None) | (Action::Pause, Some(_)) =>
            return Ok(snapshot(session).await),
        (Action::Wait, _) | (Action::Until(_), None) => false,
        (Action::Pause, None) => {
            connection.request::<requests::Pause>(PauseArguments { thread_id: program.thread(thread).await? }).await?;
            false
        }
        (Action::Continue | Action::Until(_), Some(thread_id)) => connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None }).await.map(|_| true)?,
        (Action::Next, Some(thread_id)) => connection.request::<requests::Next>(NextArguments { thread_id, single_thread: None, granularity: None }).await.map(|()| true)?,
        (Action::StepIn { into }, Some(thread_id)) => {
            let target_id = match into {
                None => None,
                Some(label) => {
                    program.needs([Capability::StepInTargets])?;
                    let frame_id = program.frame(Some(thread_id), 0).await?.id;
                    let targets = connection.request::<requests::StepInTargets>(StepInTargetsArguments { frame_id }).await?.targets;
                    let found = targets.iter().find(|target| target.label == *label).map(|target| target.id);
                    Some(found.ok_or_else(|| Retry::Target { wanted: label.clone(), held: targets.into_iter().map(|target| target.label).collect() })?)
                }
            };
            connection.request::<requests::StepIn>(StepInArguments { thread_id, single_thread: None, target_id, granularity: None }).await.map(|()| true)?
        }
        (Action::StepOut, Some(thread_id)) => connection.request::<requests::StepOut>(StepOutArguments { thread_id, single_thread: None, granularity: None }).await.map(|()| true)?,
        (Action::Goto(Location { file, line }), Some(thread_id)) => {
            program.needs([Capability::GotoTargets])?;
            let source = Place::of(session.adapter.language, file)?.source();
            let targets = connection.request::<requests::GotoTargets>(GotoTargetsArguments { source, line: u64::from(*line), column: None }).await?.targets;
            let target_id = targets.first().map(|target| target.id).ok_or_else(|| Retry::Target { wanted: format!("{file}:{line}"), held: Vec::new() })?;
            connection.request::<requests::Goto>(GotoArguments { thread_id, target_id }).await.map(|()| true)?
        }
        (Action::RestartFrame { frame }, Some(thread_id)) => {
            program.needs([Capability::RestartFrame])?;
            let frame_id = program.frame(Some(thread_id), *frame).await?.id;
            connection.request::<requests::RestartFrame>(RestartFrameArguments { frame_id }).await.map(|()| true)?
        }
    };
    session.shift(|held| held.phase.stopped().is_some_and(|stop| resumed && stop.sequence <= after).then_some(Phase::Running));
    settle(session, (action != Action::Wait).then_some(after), limit, progress, cancelled).await;
    if let Some(armed) = temporary {
        breakpoints::forget(session, DropGuard::dismiss(armed)).await?;
    }
    if action == Action::Pause && session.stops() == after && !session.state.borrow().phase.ended() {
        return Err(DerangError::Unpaused { waited: limit });
    }
    Ok(snapshot(session).await)
}
