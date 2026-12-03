use core::mem::DropGuard;
use core::time::Duration;
use core::{future, iter};
use std::collections::BTreeMap;
use std::error::Report;
use std::io;
use std::sync::Arc;

use camino::Utf8PathBuf;
use dap_types::{
    ContinueArguments, ExceptionInfoArguments, GotoArguments, GotoTargetsArguments, Module, NextArguments, PauseArguments, RestartFrameArguments, SourceArguments, SourcePresentationHint, StackFrame,
    StackFramePresentationHint, StepInArguments, StepInTargetsArguments, StepOutArguments, StoppedEventReason, Variable, requests,
};
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use rasm_mcp::{Call, Progress, Row};
use tokio::time;
use tokio_stream::wrappers::IntervalStream;
use tokio_util::sync::CancellationToken;
use url::{ParseError, Url};

use super::breakpoints::{self, Binding, Changes};
use super::inspection::{self, Selected, Thrown, thrown_rows, variable};
use super::{Capability, Cause, Core, Halt, Phase, Place, State, Stop, spelled};
use crate::adapter::GRACE;
use crate::tools::{Action, Context, Derang, Lifecycle, Location, Read, Resume, Subject, Thread};
use crate::{DerangError, Fault, Retry};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Class {
    Program,
    Library,
    Referenced,
    Collapsed,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Located {
    frame: StackFrame,
    class: Class,
    file: Option<Utf8PathBuf>,
}

#[derive(Debug)]
struct Local {
    scope: Option<String>,
    position: usize,
    value: Variable,
}

#[derive(Debug, Clone)]
pub(super) struct Visited {
    program: usize,
    thread: Option<i64>,
    sequence: u64,
    stack: Vec<StackFrame>,
    values: BTreeMap<String, String>,
}

impl Visited {
    pub(super) fn held(&self, halt: &Halt) -> Option<Vec<StackFrame>> { (self.sequence == halt.sequence).then(|| self.stack.clone()) }

    fn repeats(&self, halt: &Halt, frames: &[Located]) -> bool {
        let same = |earlier: &StackFrame, later: &StackFrame| {
            earlier.name == later.name && earlier.source.as_ref().and_then(|source| source.path.as_ref()) == later.source.as_ref().and_then(|source| source.path.as_ref())
        };
        let stacked = self.stack.len() == frames.len() && iter::zip(&self.stack, frames).all(|(earlier, later)| same(earlier, &later.frame));
        (self.program, self.thread) == (halt.program, halt.event.thread_id) && stacked
    }

    fn changed(&self, values: &BTreeMap<String, String>) -> Vec<Row> {
        let changed = self.values.keys().merge(values.keys()).dedup().filter_map(|name| match (self.values.get(name), values.get(name)) {
            (Some(was), Some(now)) if was == now => None,
            (was, now) => Some(Row::new(["changed", name.as_str()]).value(format!("{} -> {}", was.map_or("(none)", String::as_str), now.map_or("(gone)", String::as_str)))),
        });
        let changed = changed.collect_vec();
        let none = changed.is_empty().then(|| Row::new(["changed"]).value("none"));
        changed.into_iter().chain(none).collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ANSWERS]

pub(crate) async fn settle(session: &Core, after: Option<u64>, limit: Duration, progress: &Progress, cancelled: &CancellationToken) {
    let ready = |held: &State| match (&held.phase, after) {
        (Phase::Stopped(stop), Some(after)) => stop.sequence() > after,
        (Phase::Stopped(_) | Phase::Exited { code: _ } | Phase::Failed(_) | Phase::Detached, _) => true,
        (Phase::Starting | Phase::Running, _) => false,
    };
    let (mut states, began, total) = (session.state.subscribe(), time::Instant::now(), Some(limit.as_secs_f64()));
    let reported = IntervalStream::new(time::interval(Duration::from_secs(1))).for_each(|_| {
        progress.report(began.elapsed().as_secs_f64(), total, session.read(|held| held.progress.clone()));
        future::ready(())
    });
    tokio::select! {
        _ = time::timeout(limit, states.wait_for(ready)) => {},
        () = reported => {},
        () = cancelled.cancelled() => {},
    }
}

pub(crate) async fn snapshot(session: &Core) -> Vec<Row> {
    const SHOWN_FRAMES: usize = 5;
    const SHOWN_LOCALS: usize = 60;
    let (phase, halted, hits, unhit, previous) = session.read(|held| {
        let lead = held.phase.stop().and_then(|stop| stop.focus(None));
        let halted = lead.and_then(|halt| Some((halt.clone(), held.debuggees.get(halt.program)?.clone())));
        let ids = lead.and_then(|halt| halt.event.hit_breakpoint_ids.as_deref()).unwrap_or_default();
        let hit = |halt: &Halt| held.registry.requested.iter().filter(|requested| !requested.until && requested.hit_by(halt.program, ids)).map(|requested| requested.row(None)).collect_vec();
        let exited = held.registry.requested.iter().filter(|requested| matches!(held.phase, Phase::Exited { code: _ }) && !requested.until && requested.stops == 0);
        let unhit = exited.filter_map(|requested| match (requested.binding().0, requested.log()) {
            (Binding::Bound { moved: _ }, Some(_)) => None,
            (Binding::Bound { moved: _ }, None) => Some(requested.row(Some("unhit"))),
            (Binding::Pending | Binding::Failed, _) => Some(requested.row(Some("unbound"))),
        });
        (phase_row(session, held), halted, lead.map_or_default(hit), unhit.collect_vec(), held.seen.previous.clone())
    });
    let (stop, visited) = match &halted {
        None => (Vec::new(), previous),
        Some((halt, debuggee)) => 'stopped: {
            let (program, thread) = (halt.program, halt.event.thread_id);
            let thrown = thread.filter(|_| halt.event.reason == StoppedEventReason::Exception && debuggee.can(Capability::ExceptionInfo));
            let answered = OptionFuture::from(thrown.map(|thread_id| debuggee.connection.request::<Thrown>(ExceptionInfoArguments { thread_id }))).await;
            let exception = answered.map(|read| {
                read.map_or_else(
                    |error| vec![Row::new(["exception"]).value("unread").facts([Report::new(error)])],
                    |answer| {
                        let rows = thrown_rows(&answer, &inspection::evaluated(session, program, thread, None, Context::Watch));
                        rows.into_iter().map(|row| Row { rows: Vec::new(), ..row }).collect()
                    },
                )
            });
            let trace = async {
                let (frames, total) = debuggee.frames(thread, 0, None).await?;
                let fetched: u64 = frames.len().saturating_cast();
                Ok::<_, DerangError>((located(session, frames).await?, total.unwrap_or(fetched)))
            };
            let (frames, known) = match trace.await {
                Ok(listed) => listed,
                Err(error) => break 'stopped (exception.into_iter().flatten().chain([Row::new(["frames"]).value("unread").facts([Report::new(error)])]).collect(), previous),
            };
            let asked = halt.cause.is_some_and(|cause| cause != Cause::Pause) || matches!(halt.event.reason, StoppedEventReason::Step | StoppedEventReason::Goto | StoppedEventReason::Entry);
            let focus = (!asked).then(|| frames.iter().position(|located| located.class == Class::Program)).flatten().unwrap_or_default();
            let repeated = previous.as_ref().is_some_and(|before| before.repeats(halt, &frames));
            let focused = frames.get(focus);
            let excerpt = async {
                let Some(Located { frame, class: _, file }) = focused else { return Ok(Vec::new()) };
                let reference = frame.source.as_ref().and_then(|source| source.source_reference).filter(|reference| *reference > 0);
                let text = match (file, reference, frame.line) {
                    (_, _, 0) | (None, None, _) => return Ok(Vec::new()),
                    (Some(file), _, _) => fs_err::tokio::read_to_string(file).await?,
                    (None, Some(held), _) => debuggee.connection.request::<requests::Source>(SourceArguments { source: frame.source.clone(), source_reference: held }).await?.content,
                };
                let near = iter::zip(1_u64.., text.lines()).skip(frame.line.saturating_sub(3).saturating_cast()).take(5);
                Ok::<_, DerangError>(near.map(|(number, code)| Row::new(iter::chain((number == frame.line).then(|| ">".to_owned()), [number.to_string()])).value(code)).collect_vec())
            };
            let gathered = async {
                let Some(located) = focused else { return Ok(Vec::new()) };
                let scopes = inspection::scopes(session, program, debuggee, located.frame.id).await?;
                let chosen = inspection::locals(&scopes);
                let several = chosen.len() > 1;
                let read = stream::iter(chosen).then(async |scope| {
                    let listed = inspection::variables(session, program, debuggee, scope.variables_reference, None, None).await?;
                    Ok::<_, DerangError>(listed.into_iter().enumerate().map(|(position, value)| Local { scope: several.then(|| scope.name.clone()), position, value }).collect_vec())
                });
                Ok::<_, DerangError>(read.try_collect::<Vec<_>>().await?.into_iter().flatten().collect_vec())
            };
            let (source, locals) = tokio::join!(excerpt, gathered);
            let referenced = locals.iter().flatten().filter(|local| local.value.variables_reference > 0).take(SHOWN_LOCALS);
            let read = stream::iter(referenced)
                .then(async |local| (local, inspection::variables(session, program, debuggee, local.value.variables_reference, None, Some(SHOWN_LOCALS.saturating_cast())).await));
            let (children, unread): (Vec<_>, Vec<_>) = read.collect::<Vec<_>>().await.into_iter().partition_map(|(local, read)| match read {
                Ok(listed) => Either::Left(listed.into_iter().map(|child| (format!("{}.{}", local.value.name, child.name), child.value)).collect_vec()),
                Err(error) => Either::Right(error),
            });
            let values =
                locals.as_ref().ok().map(|listed| listed.iter().map(|local| (local.value.name.clone(), local.value.value.clone())).chain(children.into_iter().flatten()).collect::<BTreeMap<_, _>>());
            let changed = values.as_ref().zip(previous.as_ref().filter(|_| repeated)).map(|(now, before)| before.changed(now));
            let stack = frames.iter().map(|located| located.frame.clone()).collect_vec();
            let visited = values.map(|held| Visited { program, thread, sequence: halt.sequence, stack, values: held }).or(previous);
            let scopes = Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Scopes { thread, frame: focus, scope: None }, program: Some(program) });
            let whole = inspection::evaluated(session, program, thread, Some(focus), Context::Clipboard);
            let whole = debuggee.can(Capability::ClipboardContext).then_some(&whole as &(dyn Fn(&str) -> Call + Sync));
            let shown = match (&locals, changed) {
                (Err(error), _) => vec![Row::new(["locals"]).value("unread").facts([Report::new(error)])],
                (Ok(_), Some(changed)) => changed,
                (Ok(listed), None) => {
                    let more = listed.len().checked_sub(SHOWN_LOCALS).filter(|more| *more > 0).map(|more| Row::new(["locals"]).value(format!("{more} more")).call(scopes));
                    listed
                        .iter()
                        .take(SHOWN_LOCALS)
                        .map(|local| variable("local", local.position, &local.value, whole).facts(local.scope.as_ref().map(|name| format!("scope {name}"))).cut(2))
                        .chain(more)
                        .collect()
                }
            };
            let failed = unread.first().map(|error| Row::new(["children"]).value(format!("{} unread", unread.len())).facts([Report::new(error)]));
            let nested = source.unwrap_or_else(|error| vec![Row::new(["source"]).value("unread").facts([Report::new(error)])]);
            let (start, end) = if repeated { (focus, focus.saturating_add(1)) } else { (0, focus.max(SHOWN_FRAMES - 1).saturating_add(1).min(frames.len())) };
            let mut nested = Some(nested);
            let mut row =
                |index: usize, located: &Located| frame_row(index.saturating_cast(), located, &debuggee.modules).rows((index == focus).then(|| nested.take()).flatten().into_iter().flatten());
            let runs = frames.iter().enumerate().take(end).skip(start).chunk_by(|(index, located)| *index != focus && (*index >= SHOWN_FRAMES || located.class == Class::Collapsed));
            let window = runs.into_iter().flat_map(|(collapsed, run)| match (collapsed, run.collect_vec().as_slice()) {
                (true, [(first, earliest), .., (last, latest)]) => vec![Row::new(["frames".to_owned(), format!("{first}-{last}")]).value(format!("{} to {}", earliest.frame.name, latest.frame.name))],
                (true, listed @ ([] | [_])) | (false, listed) => listed.iter().map(|(index, located)| row(*index, located)).collect(),
            });
            let window = window.collect_vec();
            let none = frames.is_empty().then(|| Row::new(["frames"]).value("none"));
            let more = later(session, end.saturating_cast(), known, thread, Some(program)).filter(|_| !repeated);
            (exception.into_iter().flatten().chain(window).chain(none).chain(more).chain(shown).chain(failed).collect(), visited)
        }
    };
    session.state.send_modify(|held| held.seen.previous = visited);
    iter::once(phase).chain(hits).chain(stop).chain(unhit).chain(heard(session, vec!["output".to_owned()])).collect()
}

pub(crate) fn notices(session: &Core) -> Vec<Row> {
    let head = vec!["session".to_owned(), session.id.to_string()];
    let read = Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Frames { .. }, .. });
    let phase = session.read(|held| {
        let fresh = held.phase.stop().map_or_else(|| held.phase.ended() && !held.seen.ended, |stop| stop.sequence() > held.seen.stop);
        let row = fresh.then(|| phase_row(session, held));
        row.map(|row| Row { head: head.clone(), call: held.phase.stop().map(|_| read).or(row.call), ..row })
    });
    phase.into_iter().chain(heard(session, head)).collect()
}

pub(super) fn heard(session: &Core, head: Vec<String>) -> Vec<Row> {
    const SHOWN_LINES: usize = 40;
    let (carrier, mut rows) = (session.carrier(), Vec::new());
    session.state.send_modify(|held| {
        held.output.flush();
        let ended = held.debuggees.iter().map(|debuggee| debuggee.connection.is_closed()).collect_vec();
        let changed = iter::zip(&held.debuggees, &ended).enumerate().skip(carrier.saturating_add(1)).filter(|(index, (_, closed))| held.seen.children.get(*index) != Some(*closed));
        let children = changed.map(|(index, (debuggee, closed))| {
            let facts = iter::chain(debuggee.pid.map(|pid| format!("pid {pid}")), closed.then(|| "ended".to_owned()));
            Row::new(["child".to_owned(), index.to_string()]).value(&debuggee.name).facts(facts)
        });
        let children = children.collect_vec();
        let since = held.seen.output;
        let runs =
            held.output.lines.iter().filter(|line| line.index >= since && !line.origin.quiet).dedup_by_with_count(|earlier, later| (&earlier.text, &earlier.origin) == (&later.text, &later.origin));
        let runs = runs.collect_vec();
        let skipped = runs.len().saturating_sub(SHOWN_LINES);
        let read = Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Output { since }, .. });
        let earlier = (skipped > 0).then(|| Row::new(head).value(format!("{skipped} earlier output lines")).call(read));
        let shown = runs.into_iter().skip(skipped).map(|(times, line)| line.row(carrier).facts((times > 1).then(|| format!("{times} times"))).cut(0));
        rows = children.into_iter().chain(earlier).chain(shown).collect();
        held.seen.stop = held.phase.stop().map_or(held.seen.stop, Stop::sequence);
        held.seen.output = held.output.next;
        held.seen.ended = held.phase.ended();
        held.seen.children = ended;
    });
    rows
}

pub(super) async fn located(session: &Core, frames: Vec<StackFrame>) -> Result<Vec<Located>, DerangError> {
    let root = &session.adapter.environment.root;
    let read = stream::iter(frames).then(async |frame: StackFrame| {
        let path = frame.source.as_ref().and_then(|source| source.path.as_deref());
        let parsed = path.map(|given| match Url::parse(given) {
            Ok(url) => Ok(url.to_file_path().ok().and_then(|local| Utf8PathBuf::from_path_buf(local).ok()).unwrap_or_else(|| given.into())),
            Err(ParseError::RelativeUrlWithoutBase) => Ok(given.into()),
            Err(source) => Err(Fault::Source { path: given.to_owned(), source }),
        });
        let named = parsed.transpose()?;
        let file = named.filter(|named| named.is_absolute());
        let present = match OptionFuture::from(file.as_ref().map(fs_err::tokio::metadata)).await {
            Some(Ok(metadata)) => metadata.is_file(),
            Some(Err(error)) if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => false,
            Some(Err(error)) => return Err(error.into()),
            None => false,
        };
        let frame_hint = matches!(frame.presentation_hint, Some(StackFramePresentationHint::Label | StackFramePresentationHint::Subtle | StackFramePresentationHint::Deemphasize));
        let hinted = frame_hint || frame.source.as_ref().is_some_and(|source| source.presentation_hint == Some(SourcePresentationHint::Deemphasize));
        let referenced = frame.source.as_ref().and_then(|source| source.source_reference).is_some_and(|reference| reference > 0);
        let class = match (hinted, present, &file) {
            (false, true, Some(held)) if held.starts_with(root) => Class::Program,
            (false, true, _) => Class::Library,
            (false, false, _) if referenced => Class::Referenced,
            (true, _, _) | (false, false, _) => Class::Collapsed,
        };
        Ok::<_, DerangError>(Located { frame, class, file: file.filter(|_| present) })
    });
    read.try_collect().await
}

pub(super) fn frame_row(index: u64, Located { frame, class, file }: &Located, modules: &[Module]) -> Row {
    let module = frame.module_id.as_ref().and_then(|id| modules.iter().find(|module| &module.id == id)).map(|module| format!("module {}", module.name));
    let at = file.as_ref().map(|file| format!("{file}:{}", frame.line));
    let reference = frame.source.as_ref().and_then(|source| source.source_reference).filter(|reference| *reference > 0 && file.is_none());
    let referenced = reference.map(|reference| format!("ref {reference}, line {}", frame.line));
    let library = (*class == Class::Library).then(|| "library".to_owned());
    Row::new(["frame".to_owned(), index.to_string()]).value(&frame.name).facts(iter::chain(at, referenced).chain(library).chain(module))
}

pub(super) fn later(session: &Core, end: u64, known: u64, thread: Option<i64>, program: Option<usize>) -> Option<Row> {
    let read = Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Frames { thread: thread.map(Thread::Id), start: Some(end), .. }, program });
    known.checked_sub(end).filter(|more| *more > 0).map(|more| Row::new(["frames"]).value(format!("{more} more")).call(read))
}

pub(super) fn phase_row(session: &Core, held: &State) -> Row {
    let state = Row::new(["state"]).value(&held.phase);
    let resumed = |action: Action| Call::new(Derang::resume_tool_attr, &Resume { action, session: session.id, .. });
    match &held.phase {
        Phase::Starting => state.call(resumed(Action::Wait)),
        Phase::Running => state.call(resumed(Action::Wait)).rows([Row::new(["pause"]).call(resumed(Action::Pause))]),
        Phase::Stopped(stop) => {
            let told = |halt: &Halt| halt.cause.map(|cause| cause.to_string()).or_else(|| (halt.event.reason != StoppedEventReason::Unknown).then(|| spelled(&halt.event.reason)).flatten());
            let program = |halt: &Halt| (held.debuggees.len() > session.carrier().saturating_add(1)).then(|| format!("program {}", halt.program));
            let lead = stop.focus(None);
            let unasked =
                lead.filter(|halt| halt.cause.is_none() && matches!(halt.event.reason, StoppedEventReason::Exception | StoppedEventReason::InstructionBreakpoint | StoppedEventReason::Unknown));
            let stated = unasked.into_iter().flat_map(|halt| iter::chain(&halt.event.description, &halt.event.text)).collect_vec();
            let first = stated.iter().filter_map(|text| text.lines().next()).unique().map(str::to_owned);
            let facts = iter::chain(lead.and_then(told), first).chain(lead.and_then(|halt| halt.event.thread_id).map(|thread| format!("thread {thread}"))).chain(lead.and_then(program));
            let rest = stated.iter().flat_map(|text| text.lines().skip(1)).map(|line| Row::new(["output"]).value(line));
            let others = stop.halts.iter().filter(|halt| lead.is_none_or(|focus| focus.sequence != halt.sequence));
            let others =
                others.map(|halt| Row::new(iter::chain(["thread".to_owned()], halt.event.thread_id.map(|thread| thread.to_string()))).value(told(halt).unwrap_or_default()).facts(program(halt)));
            state.facts(facts).rows(rest.chain(others))
        }
        Phase::Exited { code } => state.facts([code.map_or_else(|| "code unknown".to_owned(), |code| format!("code {code}"))]),
        Phase::Failed(cause) => state.facts([Report::new(cause)]),
        Phase::Detached => state.call(Call::new(Derang::session_tool_attr, &Lifecycle::Restart { session: session.id, .. })),
    }
}

// --- [EXECUTION]

pub(crate) async fn resume(
    session: &Arc<Core>,
    Resume { action, session: _, thread, program, wait_seconds }: Resume,
    progress: &Progress,
    cancelled: &CancellationToken,
) -> Result<Vec<Row>, DerangError> {
    let after = session.read(|held| held.stops);
    let Selected { debuggee, index, thread: stopped, frames: _ } = inspection::current(session, program, true)?;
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
                breakpoints::forget(&owner, held).await.unwrap_or_else(|error| owner.note(format_args!("run-until breakpoint unremoved: {}", Report::new(error))));
            }));
        })
    });
    if let Some(armed) = &temporary {
        breakpoints::apply(session, index, Changes { places: Arc::from([armed.place.clone()]), .. }, None).await?;
    }
    let asking = |cause: Option<Cause>| {
        session.state.send_modify(|held| held.asked = cause);
        &debuggee.connection
    };
    let resumed = match (&action, stopped.map(|held| thread.unwrap_or(held))) {
        (Action::Continue | Action::Next | Action::StepIn { into: _ } | Action::StepOut | Action::Goto(_) | Action::RestartFrame { frame: _ }, None) | (Action::Pause, Some(_)) =>
            return Ok(snapshot(session).await),
        (Action::Wait, _) => false,
        (Action::Until(_), None) => {
            asking(None);
            false
        }
        (Action::Pause, None) => {
            let thread_id = debuggee.thread(thread)?;
            let paused = asking(Some(Cause::Pause)).request::<requests::Pause>(PauseArguments { thread_id }).await;
            paused.inspect_err(|_| session.state.send_modify(|held| held.asked = None)).map(|()| false)?
        }
        (Action::Continue | Action::Until(_), Some(thread_id)) => asking(None).request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None }).await.map(|_| true)?,
        (Action::Next, Some(thread_id)) => asking(None).request::<requests::Next>(NextArguments { thread_id, single_thread: None, granularity: None }).await.map(|()| true)?,
        (Action::StepIn { into }, Some(thread_id)) => {
            let target_id = match into {
                None => None,
                Some(label) => {
                    debuggee.needs([Capability::StepInTargets])?;
                    let frame_id = debuggee.frame(Some(thread_id), 0).await?.id;
                    let targets = debuggee.connection.request::<requests::StepInTargets>(StepInTargetsArguments { frame_id }).await?.targets;
                    let found = targets.iter().find(|target| target.label == *label).map(|target| target.id);
                    Some(found.ok_or_else(|| Retry::Target { wanted: label.clone(), held: targets.into_iter().map(|target| target.label).collect() })?)
                }
            };
            asking(None).request::<requests::StepIn>(StepInArguments { thread_id, single_thread: None, target_id, granularity: None }).await.map(|()| true)?
        }
        (Action::StepOut, Some(thread_id)) => asking(None).request::<requests::StepOut>(StepOutArguments { thread_id, single_thread: None, granularity: None }).await.map(|()| true)?,
        (Action::Goto(Location { file, line }), Some(thread_id)) => {
            debuggee.needs([Capability::GotoTargets])?;
            let source = Place::of(session.adapter.language, file)?.source();
            let targets = debuggee.connection.request::<requests::GotoTargets>(GotoTargetsArguments { source, line: u64::from(*line), column: None }).await?.targets;
            let target_id = targets.first().map(|target| target.id).ok_or_else(|| Retry::Target { wanted: format!("{file}:{line}"), held: Vec::new() })?;
            asking(None).request::<requests::Goto>(GotoArguments { thread_id, target_id }).await.map(|()| true)?
        }
        (Action::RestartFrame { frame }, Some(thread_id)) => {
            debuggee.needs([Capability::RestartFrame])?;
            let frame_id = debuggee.frame(Some(thread_id), *frame).await?.id;
            asking(None).request::<requests::RestartFrame>(RestartFrameArguments { frame_id }).await.map(|()| true)?
        }
    };
    if resumed {
        session.shift(|held| held.phase.stop().and_then(|stop| stop.resumed(|halt| halt.program == index && halt.sequence <= after)));
    }
    settle(session, (action != Action::Wait).then_some(after), limit, progress, cancelled).await;
    if let Some(armed) = temporary {
        breakpoints::forget(session, DropGuard::dismiss(armed)).await?;
    }
    if action == Action::Pause && session.read(|held| held.stops == after && !held.phase.ended()) {
        return Err(DerangError::Unpaused { waited: limit });
    }
    Ok(snapshot(session).await)
}
