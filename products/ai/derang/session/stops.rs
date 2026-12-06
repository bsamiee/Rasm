use core::iter;
use core::mem::DropGuard;
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
use std::io;
use std::sync::Arc;

use camino::Utf8PathBuf;
use dap_types::{
    Capabilities, ContinueArguments, ExceptionInfoArguments, GotoArguments, GotoTargetsArguments, Module, NextArguments, PauseArguments, RestartFrameArguments, ScopesArguments, SourceArguments,
    SourcePresentationHint, StackFrame, StackFramePresentationHint, StepInArguments, StepInTargetsArguments, StepOutArguments, StoppedEventReason, requests,
};
use futures::future::OptionFuture;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use rasm_mcp::{Call, Progress, Row};
use tokio::time;
use tokio_stream::wrappers::IntervalStream;
use url::{ParseError, Url};

use super::breakpoints::{self, BindingState};
use super::inspection::{self, Container, ExceptionInfo, Selection, exception_rows, variable};
use super::{Core, GRACE, Phase, Session, SourcePath, State, Stop, wire_name};
use crate::tools::{Action, Context, Derang, Evaluate, Form, Lifecycle, Location, Read, Resume, Subject, Thread};
use crate::{DerangError, Fault};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FrameClass {
    Program,
    Library,
    Referenced,
    Collapsed,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct ResolvedFrame {
    frame: StackFrame,
    class: FrameClass,
    source: Option<Either<Utf8PathBuf, u64>>,
}

#[derive(Debug, Clone)]
pub(super) struct PreviousStop {
    program: usize,
    thread: Option<i64>,
    sequence: u64,
    stack: Vec<StackFrame>,
    values: BTreeMap<String, String>,
}

impl PreviousStop {
    pub(super) fn frames_at(&self, stop: &Stop, thread: Option<i64>) -> Option<Vec<StackFrame>> { (self.sequence == stop.sequence && self.thread == thread).then(|| self.stack.clone()) }

    fn repeats(&self, stop: &Stop, thread: Option<i64>, frames: &[ResolvedFrame]) -> bool {
        let same = |(earlier, later): (&StackFrame, &ResolvedFrame)| {
            let path = |frame: &StackFrame| frame.source.as_ref().and_then(|source| source.path.clone());
            earlier.name == later.frame.name && path(earlier) == path(&later.frame)
        };
        (self.program, self.thread, self.stack.len()) == (stop.program, thread, frames.len()) && iter::zip(&self.stack, frames).all(same)
    }

    fn changed(&self, values: &BTreeMap<String, String>) -> Vec<Row> {
        let changed = self.values.keys().merge(values.keys()).dedup().filter_map(|name| match (self.values.get(name), values.get(name)) {
            (Some(was), Some(now)) if was == now => None,
            (was, now) => Some(Row::new(["changed", name.as_str()]).value(format!("{} -> {}", was.map_or("(none)", String::as_str), now.map_or("(gone)", String::as_str)))),
        });
        let changed = changed.collect_vec();
        if changed.is_empty() { vec![Row::new(["changed"]).value("none")] } else { changed }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ANSWERS]

pub(crate) async fn settle(session: &Core, after: Option<(u64, usize)>, limit: Duration, progress: &Progress) {
    let ready = |held: &State| {
        if held.phase.ended() {
            return true;
        }
        match after {
            None => held.phase.stops().is_some(),
            Some((after, program)) =>
                held.debuggees.get(program).is_none_or(|debuggee| debuggee.connection.is_closed())
                    || held.phase.stops().is_some_and(|stops| stops.iter().any(|stop| stop.program == program && stop.sequence > after)),
        }
    };
    let (began, total) = (time::Instant::now(), Some(limit.as_secs_f64()));
    let waiting = IntervalStream::new(time::interval(Duration::from_secs(1))).take_until(session.until(limit, ready).map(drop));
    waiting.for_each(async |_| progress.report(began.elapsed().as_secs_f64(), total, session.read(|held| held.progress.clone()))).await;
}

pub(crate) async fn snapshot(session: &Core) -> Vec<Row> {
    const SHOWN_FRAMES: usize = 5;
    const SHOWN_LOCALS: usize = 60;
    let unread = |subject: &str, error: &DerangError| Row::new([subject]).value("unread").facts([Report::new(error)]);
    let printed = || take_output(session, vec!["output".to_owned()]);
    let (phase, halted, told, previous, observed, ended) = session.read(|held| {
        let lead = held.phase.focus(None);
        let exited = matches!(held.phase, Phase::Exited { .. });
        let told = held.registry.requested.iter().filter_map(|requested| {
            let hit = lead.is_some_and(|stop| stop.originating_thread_stopped() && requested.hit_by(stop.program, stop.event.hit_breakpoint_ids.as_deref().unwrap_or_default()));
            let missed = match (requested.state().0, requested.log()) {
                (BindingState::Bound, Some(_)) => None,
                (BindingState::Bound, None) => Some("unhit"),
                (BindingState::Pending | BindingState::Failed, _) => Some("unbound"),
            };
            let outcome = missed.filter(|_| exited && requested.stops == 0);
            (hit || outcome.is_some()).then(|| requested.row(outcome))
        });
        let halted = lead.and_then(|stop| Some((stop.clone(), held.debuggees.get(stop.program)?.clone())));
        (phase_row(session, held), halted, told.collect_vec(), held.seen.previous.clone(), held.stops, held.phase.ended())
    });
    session.state.send_if_modified(|held| {
        let fresh = observed > held.seen.stop || (ended && !held.seen.ended);
        held.seen.stop = held.seen.stop.max(observed);
        held.seen.ended |= ended;
        fresh
    });
    let Some((stop, debuggee)) = halted else {
        return iter::once(phase).chain(told).chain(printed()).collect();
    };
    let (program, thread) = (stop.program, stop.thread(&debuggee.threads));
    let asked = |frame, context| Evaluate { session: session.id, expression: String::new(), frame, thread, program: Some(program), form: Form::Evaluated { context } };
    let thrown = thread.filter(|id| stop.event.thread_id == Some(*id) && stop.event.reason == StoppedEventReason::Exception && debuggee.capabilities.supports_exception_info_request == Some(true));
    let answered = OptionFuture::from(thrown.map(|thread_id| debuggee.connection.request::<ExceptionInfo>(ExceptionInfoArguments { thread_id }))).await;
    let exception = answered.map_or_default(|answer| match answer {
        Err(error) => vec![unread("exception", &error)],
        Ok(answer) => exception_rows(&answer, &asked(None, Context::Watch)).into_iter().map(|row| Row { rows: Vec::new(), ..row }).collect(),
    });
    let opening = iter::once(phase).chain(told).chain(exception);
    let traced = async {
        let (frames, total) = debuggee.frames(thread, 0, None).await?;
        let known = total.unwrap_or_else(|| frames.len().saturating_cast());
        Ok::<_, DerangError>((resolve_frames(session, frames).await?, known))
    };
    let (frames, known) = match traced.await {
        Ok(listed) => listed,
        Err(error) => {
            return opening.chain([unread("frames", &error)]).chain(printed()).collect();
        }
    };
    let stepped = stop.originating_thread_stopped() && (stop.cause.is_some() || matches!(stop.event.reason, StoppedEventReason::Step | StoppedEventReason::Goto | StoppedEventReason::Entry));
    let focus = frames.iter().position(|located| located.class == FrameClass::Program).filter(|_| !stepped).unwrap_or_default();
    let before = previous.filter(|before| before.repeats(&stop, thread, &frames));
    let excerpt = async {
        let Some(ResolvedFrame { frame, source, .. }) = frames.get(focus) else {
            return Ok(Vec::new());
        };
        let text = match (source, frame.line) {
            (None, _) | (_, 0) => return Ok(Vec::new()),
            (Some(Either::Left(file)), _) => fs_err::tokio::read_to_string(file).await?,
            (Some(Either::Right(reference)), _) => debuggee.connection.request::<requests::Source>(SourceArguments { source: frame.source.clone(), source_reference: *reference }).await?.content,
        };
        let near = iter::zip(1_u64.., text.lines()).skip(frame.line.saturating_sub(3).saturating_cast()).take(5);
        Ok::<_, DerangError>(near.map(|(number, code)| Row::new(iter::chain((number == frame.line).then(|| ">".to_owned()), [number.to_string()])).value(code)).collect_vec())
    };
    let whole = asked(Some(focus), Context::Clipboard);
    let whole = (debuggee.capabilities.supports_clipboard_context == Some(true)).then_some(&whole);
    let gathered = async {
        let Some(ResolvedFrame { frame, .. }) = frames.get(focus) else {
            return Ok(Vec::new());
        };
        let scopes = debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id: frame.id }).await?.scopes;
        let chosen = inspection::locals(&scopes);
        let several = chosen.len() > 1;
        let read = stream::iter(chosen).then(async |scope| {
            let (listed, ..) = inspection::variables(&debuggee, Container::from(scope), 0, None).await?;
            inspection::keep_containers(session, program, listed.iter().map(Container::from));
            let rows = listed.into_iter().enumerate().map(|(position, value)| {
                let row = variable("local", position, &value, whole).facts(several.then(|| format!("scope {}", scope.name)));
                (row.cut(2), value)
            });
            Ok::<_, DerangError>(rows.collect_vec())
        });
        Ok::<_, DerangError>(read.try_collect::<Vec<_>>().await?.into_iter().flatten().collect_vec())
    };
    let (source, locals) = tokio::join!(excerpt, gathered);
    let native = session.adapter.language.profile().native;
    let referenced = locals.iter().flatten().filter(|(_, value)| value.variables_reference > 0 && value.indexed_variables.is_none() && !native).take(SHOWN_LOCALS);
    let read = stream::iter(referenced).then(async |(_, value)| {
        let (listed, ..) = inspection::variables(&debuggee, Container::from(value), 0, Some(SHOWN_LOCALS.saturating_cast())).await?;
        Ok::<_, DerangError>(listed.into_iter().map(|child| (format!("{}.{}", value.name, child.name), child.value)).collect_vec())
    });
    let (children, refused): (Vec<_>, Vec<_>) = read.collect::<Vec<_>>().await.into_iter().partition_result();
    let failed = refused.first().map(|error| Row::new(["children"]).value(format!("{} unread", refused.len())).facts([Report::new(error)]));
    let (shown, visited) = match locals {
        Err(error) => (vec![unread("locals", &error)], None),
        Ok(listed) => {
            let values = listed.iter().map(|(_, value)| (value.name.clone(), value.value.clone())).chain(children.into_iter().flatten()).collect::<BTreeMap<_, _>>();
            let scopes = Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Scopes { thread, frame: focus, scope: None }, program: Some(program) });
            let more = listed.len().checked_sub(SHOWN_LOCALS).filter(|more| *more > 0).map(|more| Row::new(["locals"]).value(format!("{more} more")).call(scopes));
            let shown = before.as_ref().map(|earlier| earlier.changed(&values));
            let shown = shown.unwrap_or_else(|| listed.into_iter().take(SHOWN_LOCALS).map(|(row, _)| row).chain(more).collect());
            (shown, Some(PreviousStop { program, thread, sequence: stop.sequence, stack: frames.iter().map(|located| located.frame.clone()).collect(), values }))
        }
    };
    let mut nested = source.unwrap_or_else(|error| vec![unread("source", &error)]);
    let (start, end) = if before.is_some() { (focus, focus.saturating_add(1)) } else { (0, focus.max(SHOWN_FRAMES - 1).saturating_add(1).min(frames.len())) };
    let runs = frames.iter().enumerate().take(end).skip(start).chunk_by(|(index, located)| *index != focus && (*index >= SHOWN_FRAMES || located.class == FrameClass::Collapsed));
    let window = runs.into_iter().flat_map(|(collapsed, run)| match (collapsed, run.collect_vec().as_slice()) {
        (true, [(first, earliest), .., (last, latest)]) => vec![Row::new(["frames".to_owned(), format!("{first}-{last}")]).value(format!("{} to {}", earliest.frame.name, latest.frame.name))],
        (_, listed) => listed.iter().map(|(index, located)| frame_row(index.saturating_cast(), located, &debuggee.modules).rows(nested.extract_if(.., |_| *index == focus))).collect(),
    });
    let none = frames.is_empty().then(|| Row::new(["frames"]).value("none"));
    let more = more_frames(session, end.saturating_cast(), known, thread, Some(program)).filter(|_| before.is_none());
    session.state.send_if_modified(|held| {
        let Some(visited) = visited.filter(|visited| held.seen.previous.as_ref().is_none_or(|latest| latest.sequence <= visited.sequence)) else {
            return false;
        };
        held.seen.previous = Some(visited);
        true
    });
    opening.chain(window).chain(none).chain(more).chain(shown).chain(failed).chain(printed()).collect()
}

pub(crate) async fn notified(session: Session, call: impl AsyncFnOnce(Session) -> Result<Vec<Row>, DerangError>) -> Result<impl Iterator<Item = Row>, DerangError> {
    let head = vec!["session".to_owned(), session.id.to_string()];
    let read = Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Frames { .. }, .. });
    let rows = call(session.clone()).await?;
    let mut phase = None;
    session.state.send_if_modified(|held| {
        let fresh = held.phase.stops().map_or_else(|| held.phase.ended() && !held.seen.ended, |stops| stops.iter().any(|stop| stop.sequence > held.seen.stop));
        phase = fresh.then(|| {
            let row = phase_row(&session, held);
            held.seen.stop = held.stops;
            held.seen.ended = held.phase.ended();
            Row { head: head.clone(), call: held.phase.stops().map(|_| read).or(row.call), ..row }
        });
        fresh
    });
    Ok(phase.into_iter().chain(take_output(&session, head)).chain(rows))
}

pub(super) fn take_output(session: &Core, head: Vec<String>) -> Vec<Row> {
    const SHOWN_LINES: usize = 40;
    let (first_program, mut rows) = (session.first_program(), Vec::new());
    session.state.send_modify(|held| {
        held.output.flush();
        let ended = held.debuggees.iter().map(|debuggee| debuggee.connection.is_closed()).collect_vec();
        let changed = iter::zip(&held.debuggees, &ended).enumerate().skip(first_program.saturating_add(1)).filter(|(index, (_, closed))| held.seen.children.get(*index) != Some(*closed));
        let children = changed.map(|(index, (debuggee, closed))| {
            let facts = iter::chain(debuggee.pid.map(|pid| format!("pid {pid}")), closed.then(|| "ended".to_owned()));
            Row::new(["child".to_owned(), index.to_string()]).value(&debuggee.name).facts(facts)
        });
        let since = held.seen.output;
        let fresh = held.output.lines.iter().filter(|line| line.index >= since && !line.origin.quiet);
        let runs = fresh.dedup_by_with_count(|earlier, later| (&earlier.text, &earlier.origin) == (&later.text, &later.origin)).collect_vec();
        let skipped = runs.len().saturating_sub(SHOWN_LINES);
        let read = Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Output { since }, .. });
        let earlier = (skipped > 0).then(|| Row::new(head).value(format!("{skipped} earlier")).call(read));
        let shown = runs.into_iter().skip(skipped).map(|(times, line)| line.row(first_program).facts((times > 1).then(|| format!("{times} times"))).cut(0));
        rows = children.chain(earlier).chain(shown).collect();
        held.seen.output = held.output.next;
        held.seen.children = ended;
    });
    rows
}

pub(super) async fn resolve_frames(session: &Core, frames: Vec<StackFrame>) -> Result<Vec<ResolvedFrame>, DerangError> {
    let roots = [&session.adapter.root, &session.adapter.environment.root];
    let read = stream::iter(frames).then(async |frame: StackFrame| {
        let given = frame.source.as_ref();
        let reference = given.and_then(|held| held.source_reference).filter(|reference| *reference > 0);
        let parsed = given.and_then(|held| held.path.as_deref()).map(|path| match Url::parse(path) {
            Ok(url) => Ok(url.to_file_path().ok().and_then(|local| Utf8PathBuf::from_path_buf(local).ok()).unwrap_or_else(|| path.into())),
            Err(ParseError::RelativeUrlWithoutBase) => Ok(path.into()),
            Err(source) => Err(Fault::Source { path: path.to_owned(), source }),
        });
        let path = match parsed.transpose() {
            Ok(path) => path.filter(|named| named.is_absolute()),
            Err(_) if reference.is_some() => None,
            Err(error) => return Err(error.into()),
        };
        let local = path.as_ref().filter(|_| reference.is_none());
        let present = match OptionFuture::from(local.map(fs_err::tokio::metadata)).await {
            Some(Ok(metadata)) => metadata.is_file(),
            Some(Err(error)) if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => false,
            Some(Err(error)) => return Err(error.into()),
            None => false,
        };
        let subtle = matches!(frame.presentation_hint, Some(StackFramePresentationHint::Label | StackFramePresentationHint::Subtle | StackFramePresentationHint::Deemphasize));
        let class = match subtle || given.is_some_and(|held| held.presentation_hint == Some(SourcePresentationHint::Deemphasize)) {
            false if (present || reference.is_some()) && path.as_ref().is_some_and(|path| roots.iter().any(|root| path.starts_with(root))) => FrameClass::Program,
            false if present => FrameClass::Library,
            false if reference.is_some() => FrameClass::Referenced,
            _ => FrameClass::Collapsed,
        };
        let source = reference.map(Either::Right).or_else(|| path.filter(|_| present).map(Either::Left));
        Ok::<_, DerangError>(ResolvedFrame { frame, class, source })
    });
    read.try_collect().await
}

pub(super) fn frame_row(index: u64, ResolvedFrame { frame, class, source }: &ResolvedFrame, modules: &[Module]) -> Row {
    let module = frame.module_id.as_ref().and_then(|id| modules.iter().find(|module| &module.id == id)).map(|module| format!("module {}", module.name));
    let path = frame.source.as_ref().and_then(|held| held.path.as_deref());
    let at = match source {
        Some(Either::Left(file)) => Some(format!("{file}:{}", frame.line)),
        Some(Either::Right(reference)) => Some(path.map_or_else(|| format!("ref {reference}, line {}", frame.line), |path| format!("{path}:{} (ref {reference})", frame.line))),
        None => path.map(|path| format!("{path}:{}", frame.line)),
    };
    let library = (*class == FrameClass::Library).then(|| "library".to_owned());
    Row::new(["frame".to_owned(), index.to_string()]).value(&frame.name).facts(iter::chain(at, library).chain(module))
}

pub(super) fn more_frames(session: &Core, end: u64, known: u64, thread: Option<i64>, program: Option<usize>) -> Option<Row> {
    let read = Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Frames { thread: thread.map(Thread::Id), start: Some(end), .. }, program });
    known.checked_sub(end).filter(|more| *more > 0).map(|more| Row::new(["frames"]).value(format!("{more} more")).call(read))
}

pub(super) fn phase_row(session: &Core, held: &State) -> Row {
    let state = Row::new(["state"]).value(&held.phase);
    let resumed = |action: Action| Call::new(Derang::resume_tool_attr, &Resume { action, session: session.id, .. });
    match &held.phase {
        Phase::Starting => state.call(resumed(Action::Wait)),
        Phase::Running => state.call(resumed(Action::Wait)).rows([Row::new(["pause"]).call(resumed(Action::Pause))]),
        Phase::Stopped(stops) => {
            let thread = |stop: &Stop| stop.thread(&held.debuggees.get(stop.program)?.threads);
            let told = |stop: &Stop| {
                stop.originating_thread_stopped()
                    .then(|| stop.cause.map(|cause| cause.to_string()).or_else(|| (stop.event.reason != StoppedEventReason::Unknown).then(|| wire_name(&stop.event.reason))))
                    .flatten()
            };
            let program = |stop: &Stop| (held.debuggees.len() > session.first_program().saturating_add(1)).then(|| format!("program {}", stop.program));
            let lead = held.phase.focus(None);
            let unnamed = |stop: &&Stop| {
                let named =
                    matches!(stop.event.reason, StoppedEventReason::Step | StoppedEventReason::Pause | StoppedEventReason::Entry | StoppedEventReason::Goto | StoppedEventReason::FunctionBreakpoint);
                stop.originating_thread_stopped() && stop.cause.is_none() && !named
            };
            let unasked = lead.filter(unnamed);
            let stated = unasked.into_iter().flat_map(|stop| iter::chain(&stop.event.description, &stop.event.text)).collect_vec();
            let first = stated.iter().filter_map(|text| text.lines().next()).unique().map(str::to_owned);
            let facts = iter::chain(lead.and_then(told), first).chain(lead.and_then(thread).map(|thread| format!("thread {thread}"))).chain(lead.and_then(program));
            let rest = stated.iter().flat_map(|text| text.lines().skip(1)).map(|line| Row::new(["output"]).value(line));
            let address = |stop: &Stop| (stop.program, thread(stop));
            let others = stops.iter().filter(|stop| lead.is_none_or(|focus| address(stop) != address(focus))).unique_by(|stop| address(stop));
            let others = others.map(|stop| Row::new(iter::chain(["thread".to_owned()], thread(stop).map(|thread| thread.to_string()))).value(told(stop).unwrap_or_default()).facts(program(stop)));
            state.facts(facts).rows(rest.chain(others))
        }
        Phase::Exited { code } => state.facts([code.map_or_else(|| "code unknown".to_owned(), |code| format!("code {code}"))]),
        Phase::Failed(cause) => state.facts([Report::new(cause)]),
        Phase::Detached => state.call(Call::new(Derang::session_tool_attr, &Lifecycle::Restart { session: session.id, .. })),
    }
}

// --- [EXECUTION]

pub(crate) async fn resume(session: &Arc<Core>, Resume { action, thread, program, alone, wait_seconds, .. }: Resume, progress: &Progress) -> Result<Vec<Row>, DerangError> {
    let after = session.read(|held| held.stops);
    let Selection { debuggee, index, thread: stopped, stops: selected, .. } = inspection::current(session, program, action != Action::Wait)?;
    let halted = thread.map_or(stopped, |asked| selected.iter().any(|stop| stop.holds(asked)).then_some(asked));
    let single_thread = alone.then_some(true);
    debuggee.require(&Capabilities { supports_single_thread_execution_requests: single_thread, ..Capabilities::default() })?;
    let mut until = None;
    let mut resumed_all = !alone;
    match (&action, halted) {
        (Action::Continue | Action::Next | Action::StepIn { .. } | Action::StepOut | Action::Goto(_) | Action::RestartFrame { .. }, None) | (Action::Pause, Some(_)) =>
            return Ok(snapshot(session).await),
        (Action::Wait, _) => {}
        (Action::Pause, None) => {
            let thread_id = debuggee.thread(thread)?;
            debuggee.connection.request::<requests::Pause>(PauseArguments { thread_id }).await?;
        }
        (Action::Continue | Action::Until(_), _) => {
            if let Action::Until(location) = &action {
                until = Some(breakpoints::until(session, index, location).await?);
            }
            let continued = halted.map(|thread_id| debuggee.connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread }));
            let continued = OptionFuture::from(continued).await.transpose()?;
            resumed_all = continued.is_none_or(|answer| answer.all_threads_continued != Some(false));
        }
        (Action::Next, Some(thread_id)) => debuggee.connection.request::<requests::Next>(NextArguments { thread_id, single_thread, granularity: None }).await?,
        (Action::StepIn { into }, Some(thread_id)) => {
            let target = into.as_ref().map(async |label| {
                debuggee.require(&Capabilities { supports_step_in_targets_request: Some(true), ..Capabilities::default() })?;
                let frame_id = debuggee.frame(Some(thread_id), 0).await?.id;
                let targets = debuggee.connection.request::<requests::StepInTargets>(StepInTargetsArguments { frame_id }).await?.targets;
                let found = targets.iter().find(|target| target.label == *label).map(|target| target.id);
                found.ok_or_else(|| DerangError::from(Fault::Absent { given: label.clone(), held: targets.into_iter().map(|target| target.label).collect() }))
            });
            let target_id = OptionFuture::from(target).await.transpose()?;
            debuggee.connection.request::<requests::StepIn>(StepInArguments { thread_id, single_thread, target_id, granularity: None }).await?;
        }
        (Action::StepOut, Some(thread_id)) => debuggee.connection.request::<requests::StepOut>(StepOutArguments { thread_id, single_thread, granularity: None }).await?,
        (Action::Goto(Location { file, line }), Some(thread_id)) => {
            resumed_all = false;
            debuggee.require(&Capabilities { supports_goto_targets_request: Some(true), ..Capabilities::default() })?;
            let source = SourcePath::of(session.adapter.language, file)?.source();
            let targets = debuggee.connection.request::<requests::GotoTargets>(GotoTargetsArguments { source, line: u64::from(*line), column: None }).await?.targets;
            let target_id = targets.first().map(|target| target.id).ok_or_else(|| Fault::Absent { given: format!("{file}:{line}"), held: Vec::new() })?;
            debuggee.connection.request::<requests::Goto>(GotoArguments { thread_id, target_id }).await?;
        }
        (Action::RestartFrame { frame }, Some(thread_id)) => {
            resumed_all = false;
            debuggee.require(&Capabilities { supports_restart_frame: Some(true), ..Capabilities::default() })?;
            let frame_id = debuggee.frame(Some(thread_id), *frame).await?.id;
            debuggee.connection.request::<requests::RestartFrame>(RestartFrameArguments { frame_id }).await?;
        }
    }
    if halted.is_some() && action != Action::Wait {
        session.state.send_modify(|held| {
            let Some(active) = held.debuggees.get(index) else {
                return;
            };
            let only = halted.filter(|_| !resumed_all).map(|thread_id| (thread_id, &active.threads));
            held.phase.resume(index, only, after);
        });
    }
    let pausing = action == Action::Pause;
    let limit = if pausing { GRACE } else { Duration::from_secs(wait_seconds.unwrap_or(30)) };
    settle(session, (action != Action::Wait).then_some((after, index)), limit, progress).await;
    if let Some(armed) = until {
        breakpoints::forget(session, index, &DropGuard::dismiss(armed)).await?;
    }
    if pausing && session.read(|held| !held.phase.ended() && !held.phase.stops().is_some_and(|stops| stops.iter().any(|stop| stop.program == index && stop.sequence > after))) {
        return Err(DerangError::Unpaused { waited: limit });
    }
    Ok(snapshot(session).await)
}
