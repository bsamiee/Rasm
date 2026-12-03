use core::pin::pin;
use core::{iter, mem};
use std::sync::Arc;

use dap_types::{
    EvaluateArguments, EvaluateArgumentsContext, ExceptionDetails, ExceptionInfoArguments, LoadedSourcesArguments, ModuleId, ModulesArguments, Scope, ScopePresentationHint, ScopesArguments,
    SetExpressionArguments, SetVariableArguments, SourceArguments, StackFrame, StoppedEventReason, ThreadsArgument, Variable, VariablesArguments, requests,
};
use futures::future::{BoxFuture, OptionFuture};
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use rasm_mcp::{Call, Row};
use serde::{Deserialize, Serialize};

use super::{Capability, Core, Debuggee, Phase, spelled, stops};
use crate::adapter::{Feature, Liveness};
use crate::tools::{Context, Derang, Evaluate, Every, Form, Read, Subject, Thread};
use crate::{DerangError, Fault, Retry};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Selected {
    pub(super) debuggee: Debuggee,
    pub(super) index: usize,
    pub(super) thread: Option<i64>,
    pub(super) frames: Vec<StackFrame>,
}

impl Selected {
    async fn frame(&self, thread: Option<i64>, frame: usize) -> Result<StackFrame, DerangError> {
        match self.frames.get(frame).filter(|_| thread == self.thread) {
            Some(held) => Ok(held.clone()),
            None => self.debuggee.frame(thread, frame).await,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Thrown {
    exception_id: String,
    description: Option<String>,
    details: Option<ExceptionDetails>,
}

impl requests::Request for Thrown {
    type Arguments = ExceptionInfoArguments;
    type Response = Self;

    const COMMAND: &'static str = requests::ExceptionInfo::COMMAND;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

pub(crate) async fn read(session: &Core, Read { session: _, of, program: target }: Read) -> Result<Vec<Row>, DerangError> {
    fn nested<'held>(session: &'held Core, selected: &'held Selected, listed: Vec<Variable>, depth: u8) -> BoxFuture<'held, Result<Vec<Row>, DerangError>> {
        async move {
            let read = stream::iter(listed.into_iter().enumerate()).then(async |(position, value)| {
                let deeper = depth.checked_sub(1).filter(|_| value.variables_reference > 0);
                let children = OptionFuture::from(deeper.map(|_| variables(session, selected.index, &selected.debuggee, value.variables_reference, None, None))).await.transpose()?;
                let rows = OptionFuture::from(children.zip(deeper).map(|(children, deeper)| nested(session, selected, children, deeper))).await.transpose()?;
                Ok::<_, DerangError>(variable("value", position, &value, None).rows(rows.unwrap_or_default()))
            });
            read.try_collect::<Vec<_>>().await
        }
        .boxed()
    }
    let selected = current(session, target, !matches!(of, Subject::Modules { start: _, count: _, name: _ }));
    match of {
        Subject::Output { since } => {
            let (carrier, mut rows) = (session.carrier(), Vec::new());
            session.state.send_modify(|held| {
                held.output.flush();
                let next = held.output.next;
                let dropped = held.output.lines.front().map(|first| first.index.saturating_sub(since)).filter(|dropped| *dropped > 0);
                let lines = held.output.lines.iter().filter(|line| line.index >= since).map(|line| line.row(carrier)).collect_vec();
                let count = match lines.len() {
                    0 => "none".to_owned(),
                    1 => "1 line".to_owned(),
                    more => format!("{more} lines"),
                };
                let read = Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Output { since: next }, .. });
                let summary = Row::new(["output"]).value(count).facts(iter::chain(Some(format!("since {next}")), dropped.map(|dropped| format!("{dropped} older lines dropped")))).call(read);
                rows = iter::chain(lines, [summary]).collect();
                held.seen.output = held.seen.output.max(next);
            });
            Ok(rows)
        }
        Subject::Frames { thread, start, count } => {
            let (Selected { debuggee, index, thread: stopped, frames: _ }, start) = (selected?, start.unwrap_or_default());
            let (threads, grouped) = match (thread, stopped) {
                (Some(Thread::Id(asked)), _) | (None, Some(asked)) => (vec![asked], false),
                (Some(Thread::Every(Every::All)), Some(_)) => (debuggee.threads.iter().copied().collect_vec(), true),
                (Some(Thread::Every(Every::All)) | None, None) => return Ok(vec![session.read(|state| stops::phase_row(session, state))]),
            };
            let read = stream::iter(threads).then(async |id| {
                let (frames, total) = debuggee.frames(Some(id), start, count).await?;
                let end = start.saturating_add(frames.len().saturating_cast());
                let located = stops::located(session, frames).await?;
                let none = located.is_empty().then(|| Row::new(["frames"]).value("none"));
                let rows = iter::zip(start.., &located).map(|(position, held)| stops::frame_row(position, held, &debuggee.modules));
                Ok::<_, DerangError>((id, rows.chain(none).chain(stops::later(session, end, total.unwrap_or(end), Some(id), Some(index))).collect_vec()))
            });
            let pages = read.try_collect::<Vec<_>>().await?;
            Ok(pages.into_iter().flat_map(|(id, rows)| if grouped { vec![Row::new(["thread".to_owned(), id.to_string()]).rows(rows)] } else { rows }).collect())
        }
        Subject::Scopes { thread, frame, scope } => {
            let selection = selected?;
            let thread = thread.or(selection.thread);
            let frame_id = selection.frame(thread, frame).await?.id;
            let Selected { debuggee, index, thread: _, frames: _ } = selection;
            let scopes = scopes(session, index, &debuggee, frame_id).await?;
            let (shown, whole) = (locals(&scopes), evaluated(session, index, thread, Some(frame), Context::Clipboard));
            let whole = debuggee.can(Capability::ClipboardContext).then_some(&whole as &(dyn Fn(&str) -> Call + Sync));
            let chosen = scopes.iter().filter(|held| scope.as_ref().is_none_or(|name| &held.name == name)).collect_vec();
            if let (Some(name), []) = (scope.as_ref(), chosen.as_slice()) {
                return Err(Retry::Scope { name: name.clone(), held: scopes.iter().map(|held| held.name.clone()).collect() }.into());
            }
            let read = stream::iter(chosen).then(async |held| {
                let reference = held.variables_reference;
                let deferred = scope.is_none() && !shown.iter().any(|local| local.variables_reference == reference);
                let values = OptionFuture::from((reference > 0 && !deferred).then(|| variables(session, index, &debuggee, reference, None, None))).await.transpose()?.unwrap_or_default();
                let later = (reference > 0 && deferred).then(|| Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Value { reference, .. }, program: Some(index) }));
                let row =
                    Row::new(["scope", held.name.as_str()]).facts([format!("ref {reference}")]).rows(values.iter().enumerate().map(|(position, value)| variable("value", position, value, whole)));
                Ok::<_, DerangError>(Row { call: later, ..row })
            });
            Ok(iter::once(Row::new(["frame"]).value(frame)).chain(read.try_collect::<Vec<_>>().await?).collect())
        }
        Subject::Value { reference, start, count, depth } => {
            let held = selected?;
            rescoped(session, held.index, &held.debuggee, reference).await?;
            let listed = variables(session, held.index, &held.debuggee, reference, start, count).await?;
            nested(session, &held, listed, depth.map_or(0, |depth| depth.get().saturating_sub(1))).await
        }
        Subject::Threads => {
            let Selected { debuggee: _, index, thread: _, frames: _ } = selected?;
            let carrier = session.carrier();
            let (debuggees, halts) = session.read(|held| (held.debuggees.clone(), held.phase.stop().map_or_default(|stop| stop.halts.iter().cloned().collect_vec())));
            let programs = debuggees.into_iter().enumerate().skip(carrier).filter(|(program, _)| target.is_none_or(|_| *program == index));
            let read = stream::iter(programs).then(async |(program, debuggee)| {
                let stopped = halts.iter().filter(|halt| halt.program == program).collect_vec();
                let state = match (debuggee.connection.is_closed(), stopped.is_empty()) {
                    (true, _) => Liveness::Gone,
                    (false, false) => Liveness::Stopped,
                    (false, true) => Liveness::Running,
                };
                let asked = OptionFuture::from((!debuggee.connection.is_closed()).then(|| debuggee.connection.request::<requests::Threads>(ThreadsArgument {}))).await;
                let threads = match asked.transpose().map(|answered| answered.map(|held| held.threads)) {
                    Err(DerangError::Fault(Fault::Refused { command: _, message: _, detail: _ })) => None,
                    answered => answered?,
                };
                session.update(program, |own| own.threads = threads.as_ref().map_or_else(|| mem::take(&mut own.threads), |listed| listed.iter().map(|held| held.id).collect()));
                let named = threads.map_or_else(|| debuggee.threads.iter().map(|id| (*id, None)).collect_vec(), |listed| listed.into_iter().map(|held| (held.id, Some(held.name))).collect_vec());
                let rows = named.into_iter().map(|(id, name)| {
                    let reason = stopped.iter().find(|halt| halt.event.thread_id == Some(id)).and_then(|halt| spelled(&halt.event.reason)).map(|reason| format!("stopped, {reason}"));
                    Row { value: name, ..Row::new(["thread".to_owned(), id.to_string()]).facts(reason) }
                });
                Ok::<_, DerangError>(Row::new(["program".to_owned(), program.to_string()]).value(state).rows(rows))
            });
            read.try_collect().await
        }
        Subject::Modules { start, count, name } => {
            let Selected { debuggee, index, thread: _, frames: _ } = selected?;
            let (first, paged) = (start.unwrap_or_default(), name.is_none());
            let asked = (debuggee.capabilities.supports_modules_request == Some(true) && !debuggee.connection.is_closed()).then(|| {
                let arguments = ModulesArguments { start_module: start.filter(|_| paged), module_count: count.filter(|_| paged) };
                debuggee.connection.request::<requests::Modules>(arguments)
            });
            let (page, total) = match OptionFuture::from(asked).await.transpose()? {
                Some(answer) if paged => (answer.modules, answer.total_modules),
                answered => {
                    let listed = answered.map_or_else(|| debuggee.modules.clone(), |answer| answer.modules);
                    let kept = listed.into_iter().filter(|module| name.as_ref().is_none_or(|name| module.name.contains(name.as_str()))).collect_vec();
                    let total: u64 = kept.len().saturating_cast();
                    (kept.into_iter().skip(first.saturating_cast()).take(count.map_or(usize::MAX, u64::saturating_cast)).collect_vec(), Some(total))
                }
            };
            let end = first.saturating_add(page.len().saturating_cast());
            let next = Call::new(Derang::read_tool_attr, &Read { session: session.id, of: Subject::Modules { start: Some(end), count, name: name.clone() }, program: Some(index) });
            let more = total.and_then(|total| total.checked_sub(end)).filter(|more| *more > 0).map(|more| Row::new(["modules"]).value(format!("{more} more")).call(next));
            let none = page.is_empty().then(|| Row::new(["modules"]).value("none"));
            let rows = page.iter().map(|module| {
                let id = match &module.id {
                    ModuleId::Number(number) => number.to_string(),
                    ModuleId::String(text) => text.clone(),
                };
                let flags = [module.is_optimized.filter(|on| *on).map(|_| "optimized"), module.is_user_code.filter(|on| *on).map(|_| "user code")];
                let files = iter::chain(module.symbol_file_path.as_ref().map(|path| format!("symbols {path}")), module.path.as_ref().map(|path| format!("path {path}")));
                let facts = iter::once(format!("id {id}")).chain(files).chain(module.version.clone()).chain(flags.into_iter().flatten().map(str::to_owned));
                Row { value: module.symbol_status.clone(), ..Row::new(["module", module.name.as_str()]).facts(facts) }
            });
            Ok(rows.chain(none).chain(more).collect())
        }
        Subject::Sources => {
            let Selected { debuggee, index: _, thread: _, frames: _ } = selected?;
            debuggee.needs([Capability::LoadedSources])?;
            let sources = debuggee.connection.request::<requests::LoadedSources>(LoadedSourcesArguments {}).await?.sources;
            let none = sources.is_empty().then(|| Row::new(["sources"]).value("none"));
            let rows = sources.into_iter().map(|source| {
                let reference = source.source_reference.filter(|reference| *reference > 0).map(|reference| format!("ref {reference}"));
                let shown = source.path.clone().or_else(|| source.name.clone());
                Row::new(["source"]).value(shown.as_deref().unwrap_or("unnamed")).facts(iter::chain(source.name.filter(|_| source.path.is_some()), reference).chain(source.origin))
            });
            Ok(rows.chain(none).collect())
        }
        Subject::Source { reference } => {
            let Selected { debuggee, index: _, thread: _, frames: _ } = selected?;
            let answer = debuggee.connection.request::<requests::Source>(SourceArguments { source: None, source_reference: reference }).await?;
            let lines = iter::zip(1_u64.., answer.content.lines()).map(|(number, line)| Row::new([number]).value(line));
            Ok(iter::once(Row::new(["source".to_owned(), format!("ref {reference}")]).facts(answer.mime_type)).chain(lines).collect())
        }
        Subject::Exception { thread } => {
            let Selected { debuggee, index, thread: stopped, frames: _ } = selected?;
            debuggee.needs([Capability::ExceptionInfo])?;
            let thrown = session.read(|held| held.phase.stop().and_then(|stop| stop.focus(Some(index))).is_some_and(|halt| halt.event.reason == StoppedEventReason::Exception));
            let thread_id = match (thread, stopped) {
                (Some(asked), _) => asked,
                (None, Some(held)) if thrown => held,
                (None, Some(_)) => return Err(DerangError::Unthrown),
                (None, None) => return Err(DerangError::Thread),
            };
            let answer = debuggee.connection.request::<Thrown>(ExceptionInfoArguments { thread_id }).await?;
            Ok(thrown_rows(&answer, &evaluated(session, index, Some(thread_id), None, Context::Watch)))
        }
    }
}

pub(crate) async fn evaluate(session: &Core, Evaluate { session: _, expression, frame, thread, program, form }: Evaluate) -> Result<Vec<Row>, DerangError> {
    let selection = current(session, program, true)?;
    let thread = thread.or(selection.thread);
    let framed = (selection.thread.is_some() || frame.is_some()).then(|| selection.frame(thread, frame.unwrap_or_default()));
    let frame_id = OptionFuture::from(framed).await.transpose()?.map(|held| held.id);
    let Selected { debuggee, index, thread: _, frames: _ } = selection;
    let (connection, profile) = (&debuggee.connection, session.adapter.language.profile());
    let asked = |text: String, context: EvaluateArgumentsContext| EvaluateArguments { expression: text, frame_id, line: None, column: None, source: None, context: Some(context), format: None };
    let (value, kind, reference) = match form {
        Form::Set { value, reference: None } if debuggee.can(Capability::SetExpression) => {
            connection.request::<requests::SetExpression>(SetExpressionArguments { expression: expression.clone(), value, frame_id, format: None }).await?;
            let answer = connection.request::<requests::Evaluate>(asked(expression, EvaluateArgumentsContext::Watch)).await?;
            session.update(index, |own| own.origins.entry(answer.variables_reference).or_default().extend(frame_id));
            (answer.result, answer.type_, answer.variables_reference)
        }
        Form::Set { value, reference } => {
            debuggee.needs([Capability::SetVariable])?;
            let holder = match (reference, frame_id) {
                (Some(reference), _) => rescoped(session, index, &debuggee, reference).await.map(|()| reference)?,
                (None, Some(frame_id)) => {
                    let listed = scopes(session, index, &debuggee, frame_id).await?;
                    let holding = stream::iter(listed.into_iter().filter(|scope| scope.variables_reference > 0).map(Ok)).try_filter_map(async |scope: Scope| {
                        let held = variables(session, index, &debuggee, scope.variables_reference, None, None).await?;
                        Ok::<_, DerangError>(held.iter().any(|variable| variable.name == expression).then_some(scope.variables_reference))
                    });
                    pin!(holding).try_next().await?.ok_or(Retry::Undeclared { capability: Capability::SetExpression })?
                }
                (None, None) => return Err(DerangError::Thread),
            };
            let set = connection.request::<requests::SetVariable>(SetVariableArguments { variables_reference: holder, name: expression, value, format: None }).await?;
            (set.value, set.type_, set.variables_reference.unwrap_or_default())
        }
        Form::Evaluated { context } => {
            let (text, wanted, repl) = match context {
                Context::Repl => (format!("{}{expression}", profile.console), EvaluateArgumentsContext::Repl, true),
                Context::Watch => (expression, EvaluateArgumentsContext::Watch, false),
                Context::Clipboard => debuggee.needs([Capability::ClipboardContext]).map(|()| (expression, EvaluateArgumentsContext::Clipboard, false))?,
            };
            let selected = thread.zip(frame_id.map(|_| frame.unwrap_or_default())).filter(|_| repl && profile.has(Feature::Selection));
            let selecting = selected.into_iter().flat_map(|(chosen, level)| [format!("thread select -t {chosen}"), format!("frame select {level}")]);
            let commands = stream::iter(selecting.map(|command| Ok(asked(format!("{}{command}", profile.console), EvaluateArgumentsContext::Repl))));
            commands.try_for_each(async |arguments| connection.request::<requests::Evaluate>(arguments).await.map(drop)).await?;
            let answer = connection.request::<requests::Evaluate>(asked(text, wanted)).await?;
            let fenced = OptionFuture::from(repl.then(|| connection.request::<requests::Threads>(ThreadsArgument {}))).await.transpose().map(|answered| answered.map(|held| held.threads));
            let fence = match fenced {
                Err(DerangError::Fault(Fault::Refused { command: _, message: _, detail: _ })) => None,
                answered => answered?,
            };
            session.update(index, |own| {
                own.origins.entry(answer.variables_reference).or_default().extend(frame_id);
                own.threads = fence.as_ref().map_or_else(|| mem::take(&mut own.threads), |listed| listed.iter().map(|held| held.id).collect());
            });
            (answer.result, answer.type_, answer.variables_reference)
        }
    };
    let result = Row::new(["result"]).value(Some(value).filter(|value| !value.is_empty()).unwrap_or_else(|| "none".to_owned())).facts(facts(kind.as_deref(), reference));
    Ok(iter::once(result).chain(stops::heard(session, vec!["output".to_owned()])).collect())
}

// --- [PROGRAMS]

pub(super) fn current(session: &Core, target: Option<usize>, live: bool) -> Result<Selected, DerangError> {
    session.read(|held| {
        let stop = match (&held.phase, live) {
            (Phase::Failed(cause), true) => return Err(DerangError::Failed { source: Arc::clone(cause) }),
            (Phase::Exited { code }, true) => return Err(DerangError::Exited { code: *code }),
            (Phase::Detached, true) => return Err(DerangError::Detached),
            (Phase::Stopped(stop), _) => Some(stop),
            (Phase::Starting | Phase::Running, _) | (Phase::Failed(_) | Phase::Exited { code: _ } | Phase::Detached, false) => None,
        };
        let lead = stop.and_then(|stop| stop.focus(None)).map(|halt| halt.program);
        let index = target.or(lead).or_else(|| held.debuggees.iter().rposition(|debuggee| !debuggee.connection.is_closed())).unwrap_or_default();
        let debuggee = held.debuggees.get(index).cloned().ok_or(Fault::Program { index })?;
        let halt = stop.and_then(|stop| stop.focus(Some(index)));
        let frames = held.seen.previous.as_ref().zip(halt).and_then(|(visited, halt)| visited.held(halt)).unwrap_or_default();
        Ok(Selected { debuggee, index, thread: halt.and_then(|halt| halt.event.thread_id), frames })
    })
}

pub(super) async fn scopes(session: &Core, index: usize, debuggee: &Debuggee, frame_id: u64) -> Result<Vec<Scope>, DerangError> {
    let scopes = debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id }).await?.scopes;
    session.update(index, |own| scopes.iter().for_each(|scope| own.origins.entry(scope.variables_reference).or_default().extend([frame_id])));
    Ok(scopes)
}

pub(super) async fn variables(session: &Core, index: usize, debuggee: &Debuggee, reference: u64, start: Option<u64>, count: Option<u64>) -> Result<Vec<Variable>, DerangError> {
    let listed = debuggee.connection.request::<requests::Variables>(VariablesArguments { variables_reference: reference, filter: None, start, count, format: None }).await?.variables;
    session.update(index, |own| {
        let frames = own.origins.get(&reference).cloned().unwrap_or_default();
        listed.iter().filter(|value| value.variables_reference > 0).for_each(|value| own.origins.entry(value.variables_reference).or_default().extend(&frames));
    });
    Ok(listed)
}

pub(super) fn locals(scopes: &[Scope]) -> Vec<&Scope> {
    let usable = scopes.iter().filter(|scope| scope.variables_reference > 0);
    let (hinted, plain): (Vec<_>, Vec<_>) = usable.partition(|scope| matches!(scope.presentation_hint, Some(ScopePresentationHint::Locals | ScopePresentationHint::Arguments)));
    if hinted.is_empty() { plain.into_iter().filter(|scope| scope.presentation_hint.is_none()).take(1).collect() } else { hinted }
}

async fn rescoped(session: &Core, index: usize, debuggee: &Debuggee, reference: u64) -> Result<(), DerangError> {
    let frames = debuggee.origins.get(&reference).cloned().unwrap_or_default();
    let frame_id = match &frames.iter().copied().collect_vec() {
        [only] => *only,
        [] => return Err(DerangError::Expired { reference }),
        [_, _, ..] => return Err(Retry::Shared { reference, frames: frames.len() }.into()),
    };
    scopes(session, index, debuggee, frame_id).await.map(drop)
}

// --- [ROWS]

pub(super) fn evaluated(session: &Core, program: usize, thread: Option<i64>, frame: Option<usize>, context: Context) -> impl Fn(&str) -> Call + Sync {
    let id = session.id;
    move |expression: &str| {
        let asked = Evaluate { session: id, expression: expression.to_owned(), frame, thread, program: Some(program), form: Form::Evaluated { context: context.clone() } };
        Call::new(Derang::evaluate_tool_attr, &asked)
    }
}

pub(super) fn variable(label: &str, position: usize, value: &Variable, whole: Option<&(dyn Fn(&str) -> Call + Sync)>) -> Row {
    const WIDTH: usize = 400;
    let name = Some(&value.name).filter(|name| !name.is_empty()).map_or_else(|| format!("<{position}>"), Clone::clone);
    let length = value.value.chars().count();
    let shown = value.value.chars().take(WIDTH).collect::<String>();
    let cut = (length > WIDTH).then(|| format!("cut at {WIDTH} of {length} characters"));
    let call = whole.zip(value.evaluate_name.as_deref()).filter(|_| length > WIDTH).map(|(whole, expression)| whole(expression));
    let row = Row::new([label, name.as_str()]).facts(facts(value.type_.as_deref(), value.variables_reference).chain(cut));
    Row { value: (!shown.is_empty()).then_some(shown), call, ..row }
}

pub(super) fn thrown_rows(thrown: &Thrown, evaluated: &(dyn Fn(&str) -> Call + Sync)) -> Vec<Row> {
    let trace = |details: &ExceptionDetails| -> Vec<Row> {
        let lines = details.stack_trace.as_deref().into_iter().flat_map(str::lines);
        lines.filter(|line| !line.trim().is_empty()).map(|line| Row::new(["trace"]).value(line).cut(1)).collect()
    };
    let details = thrown.details.as_ref();
    let kind = details.and_then(|held| held.type_name.as_deref()).unwrap_or(&thrown.exception_id);
    let message = details.and_then(|held| held.message.as_ref()).or(thrown.description.as_ref());
    let head = Row { call: details.and_then(|held| held.evaluate_name.as_deref()).map(evaluated), ..Row::new(["exception"]).value(kind).facts(message) };
    let inner = details.and_then(|held| held.inner_exception.as_deref()).into_iter().flatten().filter(|cause| cause.type_name.is_some() || cause.message.is_some());
    let causes = inner.map(|cause| Row::new(["inner"]).value(cause.type_name.as_deref().unwrap_or("exception")).facts(&cause.message).rows(trace(cause)));
    iter::once(head.rows(details.map_or_default(trace))).chain(causes).collect()
}

fn facts(kind: Option<&str>, reference: u64) -> impl Iterator<Item = String> {
    let kind = kind.filter(|kind| !kind.is_empty()).map(|kind| format!("type {kind}"));
    iter::chain(kind, (reference > 0).then(|| format!("ref {reference}")))
}
