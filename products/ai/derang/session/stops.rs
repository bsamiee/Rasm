use core::iter;
use core::mem::DropGuard;
use core::num::NonZero;
use core::ops::Not;
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
use std::io;
use std::sync::Arc;

use camino::Utf8PathBuf;
use dap_types::{
    ContinueArguments, ExceptionInfoArguments, GotoArguments, GotoTargetsArguments, Module, NextArguments, PauseArguments, RestartFrameArguments, ScopesArguments, SourceArguments,
    SourcePresentationHint, StackFrame, StackFramePresentationHint, StepInArguments, StepOutArguments, StoppedEventReason, requests,
};
use futures::future::OptionFuture;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, EitherOrBoth, Itertools as _};
use rasm_mcp::Progress;
use rasm_mcp::report::{Call, Row};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_with::skip_serializing_none;
use tokio::time;
use tokio_stream::wrappers::IntervalStream;
use url::{ParseError, Url};

use super::breakpoints::{self, Location};
use super::inspection::{self, Container, Context, Demand, Evaluate, ExceptionInfo, Form, Read, Selection, Subject, Thread, exception_rows, variable};
use super::output::take_output;
use super::{Core, Debuggee, GRACE, Phase, SessionId, SourcePath, State, Stop, wire_name};
use crate::errors::{DerangError, Fault};
use crate::tools::{Derang, Lifecycle};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "action", rename_all = "snake_case")]
pub(crate) enum Action {
    Wait,
    Continue,
    Next,
    StepIn {
        #[schemars(description = "Call on the line to step into, by the label the adapter's step-in targets give it; the first call when absent")]
        into: Option<String>,
    },
    StepOut,
    Pause,
    Until(Location),
    #[schemars(description = "Move the stopped thread to this line without running the code between")]
    Goto(Location),
    RestartFrame {
        #[serde(default)]
        #[schemars(description = "Frame index to run again from its start, 0 the top")]
        frame: usize,
    },
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Resume {
    #[serde(flatten)]
    pub(crate) action: Action,
    pub(crate) session: SessionId,
    pub(crate) thread: Option<i64> = None,
    #[serde(default, skip_serializing_if = "Not::not")]
    #[schemars(description = "C#: keep every other thread stopped while this one runs")]
    pub(crate) alone: bool = false,
    pub(crate) program: Option<usize> = None,
    #[schemars(range(max = 300), description = "Seconds to wait for the next stop or the exit, 30 when absent")]
    pub(crate) wait_seconds: Option<u64> = None,
}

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

#[derive(Debug)]
pub(super) struct PreviousStop {
    program: usize,
    pub(super) thread: Option<i64>,
    pub(super) sequence: u64,
    pub(super) stack: Vec<FrameIdentity>,
    values: BTreeMap<String, String>,
}

#[derive(Debug)]
pub(super) struct FrameIdentity {
    pub(super) id: u64,
    name: String,
    path: Option<String>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ANSWERS]

fn unread(subject: &str, error: &DerangError) -> Row { Row::new([subject]).value("unread").facts([Report::new(error)]) }

pub(crate) async fn settle(session: &Core, after: Option<(u64, usize)>, limit: Duration, progress: &Progress) {
    let ready = |held: &State| match (held.phase.try_as_stopped_ref(), after) {
        _ if held.phase.ended() => true,
        (stops, None) => stops.is_some(),
        (stops, Some((after, program))) =>
            held.debuggees.get(program).is_none_or(|debuggee| debuggee.ended || debuggee.connection.is_closed())
                || stops.into_iter().flat_map(|stops| stops.iter()).any(|stop| stop.program == program && stop.sequence > after),
    };
    let (began, total) = (time::Instant::now(), Some(limit.as_secs_f64()));
    let waiting = IntervalStream::new(time::interval(Duration::from_secs(1))).take_until(session.until(limit, ready).map(drop));
    waiting.for_each(async |_| progress.report(began.elapsed().as_secs_f64(), total, session.read(|held| held.progress.clone()))).await;
}

pub(crate) async fn snapshot(session: &Core) -> Vec<Row> {
    let (phase, state, focused, told, previous, observed) = session.read(|held| {
        let lead = held.phase.focus(None);
        let exited = matches!(held.phase, Phase::Exited);
        let told = held.registry.requested.iter().filter_map(|requested| requested.reported(lead, exited)).collect_vec();
        let debuggee = lead.and_then(|stop| held.debuggees.get(stop.program)).cloned();
        (phase_row(session, held), held.phase.clone(), debuggee, told, held.seen.previous.clone(), held.stops)
    });
    session.state.send_if_modified(|held| {
        let seen = (held.seen.stop, held.seen.ended);
        (held.seen.stop, held.seen.ended) = (held.seen.stop.max(observed), held.seen.ended || state.ended());
        seen != (held.seen.stop, held.seen.ended)
    });
    let halted = state.focus(None).zip(focused.as_deref());
    let program = halted.map(|(stop, _)| stop.program);
    let thread = halted.and_then(|(stop, debuggee)| stop.thread(&debuggee.threads));
    let thrown = halted.zip(thread).filter(|&((stop, debuggee), id)| {
        stop.event.thread_id == Some(id) && stop.event.reason == StoppedEventReason::Exception && debuggee.capabilities.supports_exception_info_request == Some(true)
    });
    let answered = OptionFuture::from(thrown.map(|((_, debuggee), thread_id)| debuggee.connection.request::<ExceptionInfo>(ExceptionInfoArguments { thread_id }))).await;
    let watched = Evaluate { session: session.id, expression: String::new(), frame: None, thread, program, form: Form::Evaluated { context: Context::Watch } };
    let exception = answered.map_or_default(|answer| match answer {
        Err(error) => vec![unread("exception", &error)],
        Ok(answer) => exception_rows(&answer, &watched, false),
    });
    let section = OptionFuture::from(halted.map(|(stop, debuggee)| framed(session, stop, debuggee, thread, previous))).await;
    let frames = section.map(|rendered| rendered.unwrap_or_else(|error| vec![unread("frames", &error)]));
    iter::once(phase).chain(told).chain(exception).chain(frames.into_iter().flatten()).chain(take_output(session, "output")).collect()
}

async fn framed(session: &Core, stop: &Stop, debuggee: &Debuggee, thread: Option<i64>, previous: Option<Arc<PreviousStop>>) -> Result<Vec<Row>, DerangError> {
    const SHOWN_FRAMES: usize = 5;
    const SHOWN_LOCALS: usize = 60;
    fn placed(frame: &StackFrame) -> Option<&str> { frame.source.as_ref()?.path.as_deref() }
    let program = stop.program;
    let (trace, total) = debuggee.frames(thread, 0, None).await?;
    let known = total.unwrap_or_else(|| trace.len().saturating_cast());
    let frames = resolve_frames(session, trace).await?;
    let stepped = stop.originating_thread_stopped() && (stop.cause.is_some() || matches!(stop.event.reason, StoppedEventReason::Step | StoppedEventReason::Goto | StoppedEventReason::Entry));
    let focus = frames.iter().position(|located| located.class == FrameClass::Program).filter(|_| !stepped).unwrap_or_default();
    let before = previous.filter(|earlier| {
        (earlier.program, earlier.thread) == (program, thread) && earlier.stack.iter().eq_by(&frames, |was, located| was.name == located.frame.name && was.path.as_deref() == placed(&located.frame))
    });
    let excerpt = async {
        match frames.get(focus) {
            Some(ResolvedFrame { frame: StackFrame { line: 1.., .. }, source: Some(Either::Left(file)), .. }) => fs_err::tokio::read_to_string(file).await.map_err(DerangError::from),
            Some(ResolvedFrame { frame: frame @ StackFrame { line: 1.., .. }, source: Some(Either::Right(reference)), .. }) =>
                debuggee.connection.request::<requests::Source>(SourceArguments { source: frame.source.clone(), source_reference: *reference }).await.map(|answer| answer.content),
            Some(_) | None => Ok(String::new()),
        }
    };
    let clipboard = (debuggee.capabilities.supports_clipboard_context == Some(true)).then(|| Evaluate {
        session: session.id,
        expression: String::new(),
        frame: Some(focus),
        thread,
        program: Some(program),
        form: Form::Evaluated { context: Context::Clipboard },
    });
    let whole = clipboard.as_ref();
    let gathered = async {
        let scopes = OptionFuture::from(frames.get(focus).map(|located| debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id: located.frame.id }))).await.transpose()?;
        let scopes = scopes.map_or_default(|answer| answer.scopes);
        let selected = inspection::locals(&scopes);
        let chosen = scopes.into_iter().enumerate().filter_map(|(index, scope)| selected(index, &scope).then_some(scope));
        let read = stream::iter(chosen).then(async |scope| inspection::variables(debuggee, Container::from(&scope), 0, None).await.map(|(listed, ..)| (scope, listed)));
        let listed = read.try_collect::<Vec<_>>().await?;
        let containers = listed.iter().flat_map(|(scope, values)| iter::chain([Container::from(scope)], values.iter().map(Container::from)));
        inspection::keep_containers(session, program, debuggee.revision, containers);
        Ok::<_, DerangError>(listed)
    };
    let (snippet, locals) = tokio::join!(excerpt, gathered);
    let expansions = if session.start.language.profile().native { 0 } else { SHOWN_LOCALS };
    let referenced = locals.iter().flatten().flat_map(|(_, values)| values).filter(|value| value.variables_reference > 0 && value.indexed_variables.is_none()).take(expansions);
    let read = stream::iter(referenced).then(async |value| (value, inspection::variables(debuggee, Container::from(value), 0, Some(SHOWN_LOCALS.saturating_cast())).await));
    let expanded =
        read.collect::<Vec<_>>().await.into_iter().map(|(value, read)| read.map(|(listed, ..)| listed.into_iter().map(|child| (format!("{}.{}", value.name, child.name), child.value)).collect_vec()));
    let (children, refused): (Vec<_>, Vec<_>) = expanded.partition_result();
    let failed = refused.first().map(|error| Row::new(["children"]).value(format_args!("{} unread", refused.len())).facts([Report::new(error)]));
    let variables = locals
        .as_ref()
        .ok()
        .map(|kept| kept.iter().flat_map(|(_, values)| values).map(|value| (value.name.clone(), value.value.clone())).chain(children.into_iter().flatten()).collect::<BTreeMap<_, _>>());
    let paired = before.as_ref().zip(variables.as_ref()).into_iter().flat_map(|(earlier, current)| earlier.values.iter().merge_join_by(current, |(was, _), (now, _)| was.cmp(now)));
    let compared = paired.map(|pair| match pair {
        EitherOrBoth::Both((name, was), (_, now)) => (name, Some(was.as_str()), Some(now.as_str())),
        EitherOrBoth::Left((name, was)) => (name, Some(was.as_str()), None),
        EitherOrBoth::Right((name, now)) => (name, None, Some(now.as_str())),
    });
    let changed =
        compared.filter(|(_, was, now)| was != now).map(|(name, was, now)| Row::new(["changed", name.as_str()]).value(format_args!("{} -> {}", was.unwrap_or("(none)"), now.unwrap_or("(gone)"))));
    let shown = match (locals, &before) {
        (Err(error), _) => vec![unread("locals", &error)],
        (Ok(_), Some(_)) => changed.pad_using(1, |_| Row::new(["changed"]).value("none")).collect(),
        (Ok(kept), None) => {
            let scopes = Read { session: session.id, of: Subject::Scopes { thread, frame: focus, scope: None }, program: Some(program) };
            let length = kept.iter().map(|(_, values)| values.len()).sum::<usize>();
            let more = NonZero::new(length.saturating_sub(SHOWN_LOCALS)).map(|more| Row::new(["locals"]).value(format_args!("{more} more")).call(Call::new(Derang::read_tool_attr, &scopes)));
            let several = kept.len() > 1;
            let visible = kept.iter().flat_map(|(scope, values)| values.iter().enumerate().map(move |(position, value)| (scope, position, value))).take(SHOWN_LOCALS);
            visible.map(|(scope, position, value)| variable("local", position, value, whole).facts(several.then_some(format_args!("scope {}", scope.name))).cut(2)).chain(more).collect()
        }
    };
    let nested = |index: usize, line: u64| match &snippet {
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
    let rows = {
        let runs = frames.iter().enumerate().take(end).skip(start).chunk_by(|&(index, located)| index != focus && (index >= SHOWN_FRAMES || located.class == FrameClass::Collapsed));
        let window = runs.into_iter().flat_map(|(collapsed, run)| match (collapsed, run.collect_vec().as_slice()) {
            (true, [(first, earliest), .., (last, latest)]) => vec![Row::new([format_args!("frames {first}-{last}")]).value(format_args!("{} to {}", earliest.frame.name, latest.frame.name))],
            (_, apart) => apart.iter().map(|&(index, located)| frame_row(index.saturating_cast(), located, &debuggee.modules).rows(nested(index, located.frame.line))).collect(),
        });
        let more = more_frames(session, end.saturating_cast(), known, thread, Some(program)).filter(|_| before.is_none());
        window.pad_using(1, |_| Row::new(["frames"]).value("none")).chain(more).chain(shown).chain(failed).collect()
    };
    let visited = variables.map(|values| {
        let stack = frames.into_iter().map(|ResolvedFrame { frame: StackFrame { id, name, source, .. }, .. }| FrameIdentity { id, name, path: source.and_then(|source| source.path) }).collect();
        PreviousStop { program, thread, sequence: stop.sequence, stack, values }
    });
    session.state.send_if_modified(|held| {
        let newer = visited.filter(|recorded| held.seen.previous.as_ref().is_none_or(|latest| latest.sequence <= recorded.sequence));
        newer.map(|recorded| held.seen.previous = Some(Arc::new(recorded))).is_some()
    });
    Ok(rows)
}

pub(crate) fn notices(session: &Core) -> impl Iterator<Item = Row> + use<> {
    let head = format!("session {}", session.id);
    let mut phase = None;
    session.state.send_if_modified(|held| {
        let fresh = held.phase.try_as_stopped_ref().map_or_else(|| held.phase.ended() && !held.seen.ended, |stops| stops.iter().any(|stop| stop.sequence > held.seen.stop));
        phase = fresh.then(|| {
            let row = phase_row(session, held);
            (held.seen.stop, held.seen.ended) = (held.stops, held.phase.ended());
            let read = held.phase.try_as_stopped_ref().map(|_| Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Frames { thread: None, start: None, count: None }, .. }));
            Row { head: head.clone(), call: read.or(row.call), ..row }
        });
        fresh
    });
    iter::chain(phase, take_output(session, &head))
}

pub(super) async fn resolve_frames(session: &Core, frames: Vec<StackFrame>) -> Result<Vec<ResolvedFrame>, DerangError> {
    fn file(path: &str, reference: Option<u64>) -> Result<Option<Utf8PathBuf>, Fault> {
        match Url::parse(path) {
            Ok(url) => Ok(Some(url.to_file_path().ok().and_then(|local| Utf8PathBuf::from_path_buf(local).ok()).unwrap_or_else(|| path.into()))),
            Err(ParseError::RelativeUrlWithoutBase) => Ok(Some(path.into())),
            Err(_) if reference.is_some() => Ok(None),
            Err(source) => Err(Fault::Source { path: path.to_owned(), source }),
        }
    }
    let roots = [&session.adapter.root, &session.adapter.environment.root];
    stream::iter(frames)
        .then(async |frame| {
            let reference = frame.source.as_ref().and_then(|source| source.source_reference).filter(|&reference| reference > 0);
            let path = frame.source.as_ref().and_then(|source| source.path.as_deref()).map(|path| file(path, reference)).transpose()?.flatten().filter(|path| path.is_absolute());
            let inside = path.as_ref().is_some_and(|path| roots.iter().any(|root| path.starts_with(root)));
            let source = match (reference, path) {
                (Some(reference), _) => Some(Either::Right(reference)),
                (None, Some(path)) => match fs_err::tokio::metadata(&path).await {
                    Ok(metadata) => Ok(metadata.is_file().then_some(Either::Left(path))),
                    Err(error) if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => Ok(None),
                    Err(error) => Err(error),
                }?,
                (None, None) => None,
            };
            let subtle = matches!(frame.presentation_hint, Some(StackFramePresentationHint::Label | StackFramePresentationHint::Subtle | StackFramePresentationHint::Deemphasize))
                || frame.source.as_ref().is_some_and(|held| held.presentation_hint == Some(SourcePresentationHint::Deemphasize));
            let class = match (&source, subtle, inside) {
                (None, ..) | (_, true, _) => FrameClass::Collapsed,
                (Some(_), false, true) => FrameClass::Program,
                (Some(_), false, false) => FrameClass::External,
            };
            Ok(ResolvedFrame { frame, class, source })
        })
        .try_collect()
        .await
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
    let read = Read { session: session.id, of: Subject::Frames { thread: thread.map(Thread::Id), start: Some(end), count: None }, program };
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
            let others = iter::chain(lead, stops.iter()).unique_by(|stop| (stop.program, thread(stop))).skip(1);
            let others = others.map(|stop| Row::new(iter::chain([Either::Left("thread")], thread(stop).map(Either::Right))).value(told(stop).unwrap_or_default()).facts(program(stop)));
            state.facts(facts).rows(rest.chain(others))
        }
        Phase::Exited => state.facts([held.exit.map_or(Either::Left("code unknown"), |code| Either::Right(format!("code {code}")))]),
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
    let selection = inspection::current(session, program, demand)?;
    let halted = thread.map_or(selection.thread, |asked| selection.holds(asked).then_some(asked));
    let Selection { debuggee, index, .. } = selection;
    let single_thread = alone.then_some(true);
    require!(debuggee, supports_single_thread_execution_requests, alone)?;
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
            let paused = |held: &State| held.phase.ended() || held.phase.stops().any(|stop| stop.program == index && stop.sequence > after);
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
            let target_id = OptionFuture::from(into.as_deref().map(|label| debuggee.step_target(thread_id, label))).await.transpose()?;
            debuggee.connection.request::<requests::StepIn>(StepInArguments { thread_id, single_thread, target_id, granularity: None }).await.map(|()| Some(single))?
        }
        (Action::StepOut, Some(thread_id)) => debuggee.connection.request::<requests::StepOut>(StepOutArguments { thread_id, single_thread, granularity: None }).await.map(|()| Some(single))?,
        (Action::Goto(Location { file, line }), Some(thread_id)) => {
            require!(debuggee, supports_goto_targets_request)?;
            let source = SourcePath::of(session.start.language, file)?.source();
            let targets = debuggee.connection.request::<requests::GotoTargets>(GotoTargetsArguments { source, line: u64::from(*line), column: None }).await?.targets;
            let target_id = targets.first().map(|target| target.id).ok_or_else(|| Fault::Absent { given: format!("{file}:{line}"), held: Vec::new() })?;
            debuggee.connection.request::<requests::Goto>(GotoArguments { thread_id, target_id }).await.map(|()| Some(halted))?
        }
        (Action::RestartFrame { frame }, Some(thread_id)) => {
            require!(debuggee, supports_restart_frame)?;
            let frame_id = debuggee.frame(Some(thread_id), *frame).await?.id;
            debuggee.connection.request::<requests::RestartFrame>(RestartFrameArguments { frame_id }).await.map(|()| Some(halted))?
        }
    };
    session.state.send_if_modified(|held| match (resumed, halted, held.debuggees.get(index)) {
        (Some(only), Some(_), Some(active)) => {
            let unchanged = active.revision == debuggee.revision;
            held.phase.resume(index, only.zip(Some(&active.threads)), after);
            unchanged.then(|| held.invalidate(index));
            true
        }
        (Some(_) | None, ..) => false,
    });
    OptionFuture::from(resumed.map(|_| settle(session, Some((after, index)), limit, progress))).await;
    OptionFuture::from(resumed.and(until).map(async |armed| breakpoints::forget(session, index, &DropGuard::dismiss(armed)).await)).await.transpose()?;
    Ok(snapshot(session).await)
}
