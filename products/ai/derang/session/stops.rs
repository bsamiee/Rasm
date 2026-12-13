use core::iter;
use core::mem::{self, DropGuard};
use core::num::NonZero;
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
use itertools::{Either, EitherOrBoth, Itertools as _};
use rasm_mcp::{Call, Progress, Row};
use tokio::time;
use tokio_stream::wrappers::IntervalStream;
use url::{ParseError, Url};

use super::breakpoints::{self, BindingState};
use super::inspection::{self, Container, Demand, ExceptionInfo, Selection, exception_rows, variable};
use super::{Core, GRACE, Phase, Session, SourcePath, State, Stop, wire_name};
use crate::tools::{Action, Context, Derang, Evaluate, Form, Lifecycle, Location, Read, Resume, Subject, Thread};
use crate::{DerangError, Fault};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FrameClass {
    Program,
    External,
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ANSWERS]

pub(crate) async fn settle(session: &Core, after: Option<(u64, usize)>, limit: Duration, progress: &Progress) {
    let ready = |held: &State| match (held.phase.try_as_stopped_ref(), after) {
        _ if held.phase.ended() => true,
        (stops, None) => stops.is_some(),
        (stops, Some((after, program))) =>
            held.debuggees.get(program).is_none_or(|debuggee| debuggee.connection.is_closed()) || stops.into_iter().flatten().any(|stop| stop.program == program && stop.sequence > after),
    };
    let (began, total) = (time::Instant::now(), Some(limit.as_secs_f64()));
    let waiting = IntervalStream::new(time::interval(Duration::from_secs(1))).take_until(session.until(limit, ready).map(drop));
    waiting.for_each(async |_| progress.report(began.elapsed().as_secs_f64(), total, session.read(|held| held.progress.clone()))).await;
}

pub(crate) async fn snapshot(session: &Core) -> Vec<Row> {
    fn path(frame: &StackFrame) -> Option<&str> { frame.source.as_ref()?.path.as_deref() }
    const SHOWN_FRAMES: usize = 5;
    const SHOWN_LOCALS: usize = 60;
    let unread = |subject: &str, error: &DerangError| Row::new([subject]).value("unread").facts([Report::new(error)]);
    let printed = || take_output(session, "output");
    let (phase, halted, told, previous, observed, ended) = session.read(|held| {
        let lead = held.phase.focus(None);
        let exited = matches!(held.phase, Phase::Exited { .. });
        let told = held.registry.requested.iter().filter_map(|requested| match (lead, requested.state().0) {
            (Some(stop), BindingState::Failed | BindingState::Pending | BindingState::Bound) =>
                (stop.originating_thread_stopped() && requested.hit_by(stop.program, stop.event.hit_breakpoint_ids.as_deref()?)).then(|| requested.row(None)),
            (None, BindingState::Bound) => (exited && requested.stops == 0 && requested.log().is_none()).then(|| requested.row(Some("unhit"))),
            (None, BindingState::Failed | BindingState::Pending) => (exited && requested.stops == 0).then(|| requested.row(Some("unbound"))),
        });
        let halted = lead.and_then(|stop| Some((stop.clone(), held.debuggees.get(stop.program)?.clone())));
        (phase_row(session, held), halted, told.collect_vec(), held.seen.previous.clone(), held.stops, held.phase.ended())
    });
    session.state.send_if_modified(|held| {
        let seen = (held.seen.stop, held.seen.ended);
        (held.seen.stop, held.seen.ended) = (held.seen.stop.max(observed), held.seen.ended || ended);
        seen != (held.seen.stop, held.seen.ended)
    });
    match halted {
        None => iter::once(phase).chain(told).chain(printed()).collect(),
        Some((stop, debuggee)) => {
            let (program, thread) = (stop.program, stop.thread(&debuggee.threads));
            let asked = |frame, context| Evaluate { session: session.id, expression: String::new(), frame, thread, program: Some(program), form: Form::Evaluated { context } };
            let thrown =
                thread.filter(|id| stop.event.thread_id == Some(*id) && stop.event.reason == StoppedEventReason::Exception && debuggee.capabilities.supports_exception_info_request == Some(true));
            let answered = OptionFuture::from(thrown.map(|thread_id| debuggee.connection.request::<ExceptionInfo>(ExceptionInfoArguments { thread_id }))).await;
            let exception = answered.map_or_default(|answer| match answer {
                Err(error) => vec![unread("exception", &error)],
                Ok(answer) => exception_rows(&answer, &asked(None, Context::Watch)).into_iter().map(|row| Row { rows: Vec::new(), ..row }).collect(),
            });
            let opening = iter::once(phase).chain(told).chain(exception);
            let traced = try bikeshed Result<_, DerangError> {
                let (frames, total) = debuggee.frames(thread, 0, None).await?;
                let known = total.unwrap_or_else(|| frames.len().saturating_cast());
                (resolve_frames(session, frames).await?, known)
            };
            match traced {
                Err(error) => opening.chain([unread("frames", &error)]).chain(printed()).collect(),
                Ok((frames, known)) => {
                    let stepped =
                        stop.originating_thread_stopped() && (stop.cause.is_some() || matches!(stop.event.reason, StoppedEventReason::Step | StoppedEventReason::Goto | StoppedEventReason::Entry));
                    let focus = frames.iter().position(|located| located.class == FrameClass::Program).filter(|_| !stepped).unwrap_or_default();
                    let before = previous
                        .filter(|before| {
                            (before.program, before.thread) == (stop.program, thread)
                                && before.stack.iter().eq_by(&frames, |was, located| was.name == located.frame.name && path(was) == path(&located.frame))
                        })
                        .map(|before| before.values);
                    let excerpt = async {
                        match frames.get(focus) {
                            Some(ResolvedFrame { frame: frame @ StackFrame { line: 1.., .. }, source: Some(source), .. }) => Ok::<_, DerangError>(match source {
                                Either::Left(file) => fs_err::tokio::read_to_string(file).await?,
                                Either::Right(reference) =>
                                    debuggee.connection.request::<requests::Source>(SourceArguments { source: frame.source.clone(), source_reference: *reference }).await?.content,
                            }),
                            Some(_) | None => Ok(String::new()),
                        }
                    };
                    let whole = (debuggee.capabilities.supports_clipboard_context == Some(true)).then(|| asked(Some(focus), Context::Clipboard));
                    let gathered = async {
                        match frames.get(focus) {
                            None => Ok(Vec::new()),
                            Some(ResolvedFrame { frame, .. }) => {
                                let scopes = debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id: frame.id }).await?.scopes;
                                let chosen = inspection::locals(&scopes);
                                let several = chosen.len() > 1;
                                let read = stream::iter(chosen).then(async |scope| {
                                    let (listed, ..) = inspection::variables(&debuggee, Container::from(scope), 0, None).await?;
                                    inspection::keep_containers(session, program, listed.iter().map(Container::from));
                                    let rows = listed.into_iter().enumerate().map(|(position, value)| {
                                        let row = variable("local", position, &value, whole.as_ref()).facts(several.then(|| format!("scope {}", scope.name)));
                                        (row.cut(2), value)
                                    });
                                    Ok::<_, DerangError>(rows.collect_vec())
                                });
                                read.flat_map(|batch| {
                                    stream::iter(match batch {
                                        Ok(rows) => Either::Left(rows.into_iter().map(Ok)),
                                        Err(error) => Either::Right(iter::once(Err(error))),
                                    })
                                })
                                .try_collect()
                                .await
                            }
                        }
                    };
                    let (source, locals) = tokio::join!(excerpt, gathered);
                    let native = session.adapter.language.profile().native;
                    let referenced = locals.iter().flatten().filter(|(_, value)| value.variables_reference > 0 && value.indexed_variables.is_none() && !native).take(SHOWN_LOCALS);
                    let read = stream::iter(referenced).then(async |(_, value)| {
                        let (listed, ..) = inspection::variables(&debuggee, Container::from(value), 0, Some(SHOWN_LOCALS.saturating_cast())).await?;
                        Ok::<_, DerangError>(listed.into_iter().map(|child| (format!("{}.{}", value.name, child.name), child.value)).collect_vec())
                    });
                    let (children, refused): (Vec<_>, Vec<_>) = read.collect::<Vec<_>>().await.into_iter().partition_result();
                    let failed = refused.first().map(|error| Row::new(["children"]).value(format_args!("{} unread", refused.len())).facts([Report::new(error)]));
                    let (shown, visited) = match locals {
                        Err(error) => (vec![unread("locals", &error)], None),
                        Ok(listed) => {
                            let values = listed.iter().map(|(_, value)| (value.name.clone(), value.value.clone())).chain(children.into_iter().flatten()).collect::<BTreeMap<_, _>>();
                            let scopes = Read { session: session.id, of: Subject::Scopes { thread, frame: focus, .. }, program: Some(program) };
                            let more = NonZero::new(listed.len().saturating_sub(SHOWN_LOCALS))
                                .map(|more| Row::new(["locals"]).value(format_args!("{more} more")).call(Call::new(Derang::read_tool_attr, &scopes)));
                            let shown = match &before {
                                Some(earlier) => earlier
                                    .iter()
                                    .merge_join_by(&values, |(was, _), (now, _)| was.cmp(now))
                                    .filter_map(|pair| {
                                        let (name, was, now) = match pair {
                                            EitherOrBoth::Both((name, was), (_, now)) => (name, Some(was.as_str()), Some(now.as_str())),
                                            EitherOrBoth::Left((name, was)) => (name, Some(was.as_str()), None),
                                            EitherOrBoth::Right((name, now)) => (name, None, Some(now.as_str())),
                                        };
                                        (was != now).then(|| Row::new(["changed", name.as_str()]).value(format_args!("{} -> {}", was.unwrap_or("(none)"), now.unwrap_or("(gone)"))))
                                    })
                                    .pad_using(1, |_| Row::new(["changed"]).value("none"))
                                    .collect(),
                                None => listed.into_iter().take(SHOWN_LOCALS).map(|(row, _)| row).chain(more).collect(),
                            };
                            (shown, Some(PreviousStop { program, thread, sequence: stop.sequence, stack: frames.iter().map(|located| located.frame.clone()).collect(), values }))
                        }
                    };
                    let nested = |index: usize, line: u64| match &source {
                        _ if index != focus => Vec::new(),
                        Err(error) => vec![unread("source", error)],
                        Ok(text) => {
                            let near = iter::zip(1_u64.., text.lines()).skip(line.saturating_sub(3).saturating_cast()).take(5);
                            near.map(|(number, code)| Row::new(iter::chain((number == line).then_some(Either::Left(">")), [Either::Right(number)])).value(code)).collect()
                        }
                    };
                    let (start, end) = match &before {
                        Some(_) => (focus, focus + 1),
                        None => (0, SHOWN_FRAMES.max(focus + 1).min(frames.len())),
                    };
                    let runs = frames.iter().enumerate().take(end).skip(start).chunk_by(|(index, located)| *index != focus && (*index >= SHOWN_FRAMES || located.class == FrameClass::Collapsed));
                    let window = runs.into_iter().flat_map(|(collapsed, run)| match (collapsed, run.collect_vec().as_slice()) {
                        (true, [(first, earliest), .., (last, latest)]) => {
                            vec![Row::new([format_args!("frames {first}-{last}")]).value(format_args!("{} to {}", earliest.frame.name, latest.frame.name))]
                        }
                        (_, listed) => listed.iter().map(|(index, located)| frame_row(index.saturating_cast(), located, &debuggee.modules).rows(nested(*index, located.frame.line))).collect(),
                    });
                    let more = more_frames(session, end.saturating_cast(), known, thread, Some(program)).filter(|_| before.is_none());
                    session.state.send_if_modified(|held| {
                        visited.filter(|visited| held.seen.previous.as_ref().is_none_or(|latest| latest.sequence <= visited.sequence)).map(|visited| held.seen.previous = Some(visited)).is_some()
                    });
                    opening.chain(window.pad_using(1, |_| Row::new(["frames"]).value("none"))).chain(more).chain(shown).chain(failed).chain(printed()).collect()
                }
            }
        }
    }
}

pub(crate) async fn notified(session: Session, call: impl AsyncFnOnce(Session) -> Result<Vec<Row>, DerangError>) -> Result<impl Iterator<Item = Row>, DerangError> {
    let head = format!("session {}", session.id);
    let rows = call(session.clone()).await?;
    let mut phase = None;
    session.state.send_if_modified(|held| {
        let fresh = held.phase.try_as_stopped_ref().map_or_else(|| held.phase.ended() && !held.seen.ended, |stops| stops.iter().any(|stop| stop.sequence > held.seen.stop));
        phase = fresh.then(|| {
            let row = phase_row(&session, held);
            (held.seen.stop, held.seen.ended) = (held.stops, held.phase.ended());
            let read = held.phase.try_as_stopped_ref().map(|_| Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Frames { .. }, .. }));
            Row { head: head.clone(), call: read.or(row.call), ..row }
        });
        fresh
    });
    Ok(iter::chain(phase, take_output(&session, &head)).chain(rows))
}

pub(super) fn take_output(session: &Core, head: &str) -> Vec<Row> {
    const SHOWN_LINES: usize = 40;
    let (first_program, mut rows) = (session.first_program(), Vec::new());
    session.state.send_modify(|held| {
        held.output.flush();
        let since = mem::replace(&mut held.seen.output, held.output.next);
        let known = mem::replace(&mut held.seen.children, held.debuggees.iter().map(|debuggee| debuggee.connection.is_closed()).collect());
        let changed = iter::zip(&held.debuggees, &held.seen.children).enumerate().skip(first_program.strict_add(1)).filter(|(index, (_, closed))| known.get(*index) != Some(*closed));
        let children = changed.map(|(index, (debuggee, closed))| {
            let facts = iter::chain(debuggee.pid.map(|pid| Either::Left(format!("pid {pid}"))), closed.then_some(Either::Right("ended")));
            Row::new([format_args!("child {index}")]).value(&debuggee.name).facts(facts)
        });
        let fresh = held.output.lines.iter().filter(|line| line.index >= since && !line.origin.quiet);
        let runs = fresh.dedup_by_with_count(|earlier, later| (&earlier.text, &earlier.origin) == (&later.text, &later.origin)).collect_vec();
        let skipped = runs.len().saturating_sub(SHOWN_LINES);
        let read = Read { session: session.id, of: Subject::Output { since }, .. };
        let earlier = (skipped > 0).then(|| Row::new([head]).value(format_args!("{skipped} earlier")).call(Call::new(Derang::read_tool_attr, &read)));
        let shown = runs.into_iter().skip(skipped).map(|(times, line)| line.row(first_program).facts((times > 1).then(|| format!("{times} times"))).cut(0));
        rows = children.chain(earlier).chain(shown).collect();
    });
    rows
}

pub(super) async fn resolve_frames(session: &Core, frames: Vec<StackFrame>) -> Result<Vec<ResolvedFrame>, DerangError> {
    let roots = [&session.adapter.root, &session.adapter.environment.root];
    let read = stream::iter(frames).then(async |frame: StackFrame| {
        let given = frame.source.as_ref();
        let reference = given.and_then(|held| held.source_reference).filter(|reference| *reference > 0);
        let named = match given.and_then(|held| held.path.as_deref()).map(|path| (path, Url::parse(path))) {
            Some((path, Ok(url))) => Ok(Some(url.to_file_path().ok().and_then(|local| Utf8PathBuf::from_path_buf(local).ok()).unwrap_or_else(|| path.into()))),
            Some((path, Err(ParseError::RelativeUrlWithoutBase))) => Ok(Some(path.into())),
            Some((path, Err(source))) if reference.is_none() => Err(Fault::Source { path: path.to_owned(), source }),
            Some((_, Err(_))) | None => Ok(None),
        }?;
        let path = named.filter(|path| path.is_absolute());
        let inside = path.as_ref().is_some_and(|path| roots.iter().any(|root| path.starts_with(root)));
        let source = match (reference, path) {
            (Some(reference), _) => Some(Either::Right(reference)),
            (None, None) => None,
            (None, Some(path)) => match fs_err::tokio::metadata(&path).await {
                Ok(metadata) => Ok(metadata.is_file().then_some(Either::Left(path))),
                Err(error) if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => Ok(None),
                Err(error) => Err(error),
            }?,
        };
        let subtle = matches!(frame.presentation_hint, Some(StackFramePresentationHint::Label | StackFramePresentationHint::Subtle | StackFramePresentationHint::Deemphasize))
            || given.is_some_and(|held| held.presentation_hint == Some(SourcePresentationHint::Deemphasize));
        let class = match (&source, subtle, inside) {
            (None, ..) | (_, true, _) => FrameClass::Collapsed,
            (Some(_), false, true) => FrameClass::Program,
            (Some(_), false, false) => FrameClass::External,
        };
        Ok::<_, DerangError>(ResolvedFrame { frame, class, source })
    });
    read.try_collect().await
}

pub(super) fn frame_row(index: u64, ResolvedFrame { frame, class, source }: &ResolvedFrame, modules: &[Module]) -> Row {
    let at = match (source, frame.source.as_ref().and_then(|held| held.path.as_ref())) {
        (Some(Either::Left(file)), _) => Some(format!("{file}:{}", frame.line)),
        (Some(Either::Right(reference)), Some(path)) => Some(format!("{path}:{} (ref {reference})", frame.line)),
        (Some(Either::Right(reference)), None) => Some(format!("ref {reference}, line {}", frame.line)),
        (None, path) => path.map(|path| format!("{path}:{}", frame.line)),
    };
    let library = (*class == FrameClass::External && source.as_ref().is_some_and(Either::is_left)).then(|| "library".to_owned());
    let module = frame.module_id.as_ref().and_then(|id| modules.iter().find(|module| &module.id == id)).map(|module| format!("module {}", module.name));
    Row::new([format_args!("frame {index}")]).value(&frame.name).facts(iter::chain(at, library).chain(module))
}

pub(super) fn more_frames(session: &Core, end: u64, known: u64, thread: Option<i64>, program: Option<usize>) -> Option<Row> {
    let read = Read { session: session.id, of: Subject::Frames { thread: thread.map(Thread::Id), start: Some(end), .. }, program };
    NonZero::new(known.saturating_sub(end)).map(|more| Row::new(["frames"]).value(format_args!("{more} more")).call(Call::new(Derang::read_tool_attr, &read)))
}

pub(super) fn phase_row(session: &Core, held: &State) -> Row {
    let state = Row::new(["state"]).value(&held.phase);
    let resumed = |action: Action| Call::new(Derang::resume_tool_attr, &Resume { action, session: session.id, .. });
    match &held.phase {
        Phase::Starting => state.call(resumed(Action::Wait)),
        Phase::Running => state.call(resumed(Action::Wait)).rows([Row::new(["pause"]).call(resumed(Action::Pause))]),
        Phase::Stopped(stops) => {
            let lead = held.phase.focus(None);
            let thread = |stop: &Stop| stop.thread(&held.debuggees.get(stop.program)?.threads);
            let told = |stop: &Stop| match (stop.originating_thread_stopped(), stop.cause, &stop.event.reason) {
                (false, ..) | (true, None, StoppedEventReason::Unknown) => None,
                (true, Some(cause), _) => Some(cause.to_string()),
                (true, None, reason) => Some(wire_name(reason)),
            };
            let program = |stop: &Stop| (held.debuggees.len() > session.first_program().strict_add(1)).then(|| format!("program {}", stop.program));
            let unasked = lead.filter(|stop| {
                let named =
                    matches!(stop.event.reason, StoppedEventReason::Step | StoppedEventReason::Pause | StoppedEventReason::Entry | StoppedEventReason::Goto | StoppedEventReason::FunctionBreakpoint);
                stop.originating_thread_stopped() && stop.cause.is_none() && !named
            });
            let stated = unasked.into_iter().flat_map(|stop| iter::chain(&stop.event.description, &stop.event.text)).collect_vec();
            let first = stated.iter().filter_map(|text| text.lines().next()).unique().map(str::to_owned);
            let facts = iter::chain(lead.and_then(told), first).chain(lead.and_then(thread).map(|thread| format!("thread {thread}"))).chain(lead.and_then(program));
            let rest = stated.iter().flat_map(|text| text.lines().skip(1)).map(|line| Row::new(["output"]).value(line));
            let others = iter::chain(lead, stops).unique_by(|stop| (stop.program, thread(stop))).skip(1);
            let others = others.map(|stop| Row::new(iter::chain([Either::Left("thread")], thread(stop).map(Either::Right))).value(told(stop).unwrap_or_default()).facts(program(stop)));
            state.facts(facts).rows(rest.chain(others))
        }
        Phase::Exited { code } => state.facts([code.map_or(Either::Left("code unknown"), |code| Either::Right(format!("code {code}")))]),
        Phase::Failed(cause) => state.facts([Report::new(cause)]),
        Phase::Detached => state.call(Call::new(Derang::session_tool_attr, &Lifecycle::Restart { session: session.id, .. })),
    }
}

// --- [EXECUTION]

pub(crate) async fn resume(session: &Arc<Core>, Resume { action, thread, program, alone, wait_seconds, .. }: Resume, progress: &Progress) -> Result<Vec<Row>, DerangError> {
    let after = session.read(|held| held.stops);
    let demand = match action {
        Action::Wait => Demand::Recorded,
        Action::Continue | Action::Next | Action::StepIn { .. } | Action::StepOut | Action::Pause | Action::Until(_) | Action::Goto(_) | Action::RestartFrame { .. } => Demand::Live,
    };
    let Selection { debuggee, index, thread: stopped, stops: selected, .. } = inspection::current(session, program, demand)?;
    let halted = thread.map_or(stopped, |asked| selected.iter().any(|stop| stop.holds(asked)).then_some(asked));
    let single_thread = alone.then_some(true);
    debuggee.require(&Capabilities { supports_single_thread_execution_requests: single_thread, ..Capabilities::default() })?;
    let limit = Duration::from_secs(wait_seconds.unwrap_or(30));
    let single = halted.filter(|_| alone);
    let until = match &action {
        Action::Until(location) => Some(breakpoints::until(session, index, location).await?),
        Action::Wait | Action::Continue | Action::Next | Action::StepIn { .. } | Action::StepOut | Action::Pause | Action::Goto(_) | Action::RestartFrame { .. } => None,
    };
    let resumed = match (&action, halted) {
        (Action::Continue | Action::Next | Action::StepIn { .. } | Action::StepOut | Action::Goto(_) | Action::RestartFrame { .. }, None) | (Action::Pause, Some(_)) => None,
        (Action::Wait, _) => {
            settle(session, None, limit, progress).await;
            None
        }
        (Action::Pause, None) => {
            let thread_id = debuggee.thread(thread)?;
            debuggee.connection.request::<requests::Pause>(PauseArguments { thread_id }).await?;
            settle(session, Some((after, index)), GRACE, progress).await;
            let paused = |held: &State| held.phase.ended() || held.phase.try_as_stopped_ref().into_iter().flatten().any(|stop| stop.program == index && stop.sequence > after);
            session.read(paused).ok_or(DerangError::Unpaused { waited: GRACE })?;
            None
        }
        (Action::Continue | Action::Until(_), _) => {
            let continued = halted.map(|thread_id| debuggee.connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread }));
            let answer = OptionFuture::from(continued).await.transpose()?;
            Some(halted.filter(|_| answer.is_some_and(|answer| answer.all_threads_continued == Some(false))))
        }
        (Action::Next, Some(thread_id)) => debuggee.connection.request::<requests::Next>(NextArguments { thread_id, single_thread, granularity: None }).await.map(|()| Some(single))?,
        (Action::StepIn { into }, Some(thread_id)) => {
            let target = into.as_ref().map(async |label| {
                debuggee.require(&Capabilities { supports_step_in_targets_request: Some(true), ..Capabilities::default() })?;
                let frame_id = debuggee.frame(Some(thread_id), 0).await?.id;
                let targets = debuggee.connection.request::<requests::StepInTargets>(StepInTargetsArguments { frame_id }).await?.targets;
                let found = targets.iter().find(|target| target.label == *label).map(|target| target.id);
                found.ok_or_else(|| DerangError::from(Fault::Absent { given: label.clone(), held: targets.into_iter().map(|target| target.label).collect() }))
            });
            let target_id = OptionFuture::from(target).await.transpose()?;
            debuggee.connection.request::<requests::StepIn>(StepInArguments { thread_id, single_thread, target_id, granularity: None }).await.map(|()| Some(single))?
        }
        (Action::StepOut, Some(thread_id)) => debuggee.connection.request::<requests::StepOut>(StepOutArguments { thread_id, single_thread, granularity: None }).await.map(|()| Some(single))?,
        (Action::Goto(Location { file, line }), Some(thread_id)) => {
            debuggee.require(&Capabilities { supports_goto_targets_request: Some(true), ..Capabilities::default() })?;
            let source = SourcePath::of(session.adapter.language, file)?.source();
            let targets = debuggee.connection.request::<requests::GotoTargets>(GotoTargetsArguments { source, line: u64::from(*line), column: None }).await?.targets;
            let target_id = targets.first().map(|target| target.id).ok_or_else(|| Fault::Absent { given: format!("{file}:{line}"), held: Vec::new() })?;
            debuggee.connection.request::<requests::Goto>(GotoArguments { thread_id, target_id }).await.map(|()| Some(halted))?
        }
        (Action::RestartFrame { frame }, Some(thread_id)) => {
            debuggee.require(&Capabilities { supports_restart_frame: Some(true), ..Capabilities::default() })?;
            let frame_id = debuggee.frame(Some(thread_id), *frame).await?.id;
            debuggee.connection.request::<requests::RestartFrame>(RestartFrameArguments { frame_id }).await.map(|()| Some(halted))?
        }
    };
    match resumed {
        None => Ok(snapshot(session).await),
        Some(only) => {
            session
                .state
                .send_if_modified(|held| halted.and_then(|_| held.debuggees.get(index)).map(|active| held.phase.resume(index, only.map(|thread_id| (thread_id, &active.threads)), after)).is_some());
            settle(session, Some((after, index)), limit, progress).await;
            OptionFuture::from(until.map(async |armed| breakpoints::forget(session, index, &DropGuard::dismiss(armed)).await)).await.transpose()?;
            Ok(snapshot(session).await)
        }
    }
}
