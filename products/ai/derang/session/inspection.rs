use core::iter;
use std::sync::Arc;

use dap_types::{
    EvaluateArguments, EvaluateArgumentsContext, ExceptionDetails, ExceptionInfoArguments, LoadedSourcesArguments, ModulesArguments, Scope, ScopePresentationHint, ScopesArguments,
    SetExpressionArguments, SetVariableArguments, SourceArguments, ThreadsArgument, Variable, VariablesArguments, requests,
};
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use rasm_mcp::{Call, Row};
use serde::{Deserialize, Serialize};

use super::{Capability, Core, Debuggee, Phase, stops};
use crate::tools::{Context, Derang, Evaluate, Form, Read, Subject};
use crate::{DerangError, Fault, Retry};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Selected {
    pub(super) debuggee: Debuggee,
    pub(super) index: usize,
    pub(super) thread: Option<i64>,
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
    let selected = current(session, target);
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
            let (Selected { debuggee, index, thread: stopped }, start) = (selected?, start.unwrap_or_default());
            let (frames, total) = debuggee.frames(thread.or(stopped), start, count).await?;
            let end = start.saturating_add(frames.len().saturating_cast());
            let located = stops::located(session, frames).await?;
            let none = located.is_empty().then(|| Row::new(["frames"]).value("none"));
            let rows = iter::zip(start.., &located).map(|(position, held)| stops::frame_row(position, held, &debuggee.modules));
            Ok(rows.chain(none).chain(stops::later(session, end, total.unwrap_or(end), Some(index))).collect())
        }
        Subject::Scopes { thread, frame, scope } => {
            let Selected { debuggee, index, thread: stopped } = selected?;
            let frame_id = debuggee.frame(thread.or(stopped), frame).await?.id;
            let scopes = scopes(session, index, &debuggee, frame_id).await?;
            let chosen = scopes.iter().filter(|held| scope.as_ref().is_none_or(|name| &held.name == name)).collect_vec();
            if let (Some(name), []) = (scope.as_ref(), chosen.as_slice()) {
                return Err(Retry::Scope { name: name.clone(), held: scopes.iter().map(|held| held.name.clone()).collect() }.into());
            }
            let read = stream::iter(chosen.into_iter().enumerate()).then(async |(position, held)| {
                let deferred = held.expensive || held.presentation_hint == Some(ScopePresentationHint::Registers) || held.variables_reference == 0 || (scope.is_none() && position > 0);
                let values = OptionFuture::from((!deferred).then(|| variables(session, index, &debuggee, held.variables_reference, None, None))).await.transpose()?.unwrap_or_default();
                let facts = iter::once(format!("ref {}", held.variables_reference)).chain(deferred.then(|| "read by its ref".to_owned()));
                Ok::<_, DerangError>(Row::new(["scope", held.name.as_str()]).facts(facts).rows(values.iter().map(|value| variable(&held.name.to_lowercase(), value))))
            });
            Ok(iter::once(Row::new(["frame"]).value(frame)).chain(read.try_collect::<Vec<_>>().await?).collect())
        }
        Subject::Value { reference, start, count } => {
            let Selected { debuggee, index, thread: _ } = selected?;
            rescoped(session, index, &debuggee, reference).await?;
            Ok(variables(session, index, &debuggee, reference, start, count).await?.iter().map(|value| variable("value", value)).collect())
        }
        Subject::Threads => {
            let Selected { debuggee, index, thread: stopped } = selected?;
            let threads = debuggee.connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads;
            session.update(index, |own| own.threads = threads.iter().map(|held| held.id).collect());
            Ok(threads.into_iter().map(|held| Row::new(["thread".to_owned(), held.id.to_string()]).value(held.name).facts((Some(held.id) == stopped).then_some("stopped"))).collect())
        }
        Subject::Modules { start, count } => {
            let Selected { debuggee, index: _, thread: _ } = selected?;
            let listed = match debuggee.capabilities.supports_modules_request {
                Some(true) => debuggee.connection.request::<requests::Modules>(ModulesArguments { start_module: start, module_count: count }).await?.modules,
                Some(false) | None => debuggee.modules.iter().skip(start.unwrap_or_default().saturating_cast()).take(count.map_or(usize::MAX, u64::saturating_cast)).cloned().collect(),
            };
            let rows = listed.iter().map(|module| {
                let flags = [module.is_optimized.filter(|on| *on).map(|_| "optimized"), module.is_user_code.filter(|on| *on).map(|_| "user code")];
                let facts = iter::chain(&module.symbol_file_path, &module.path).cloned().chain(module.version.clone()).chain(flags.into_iter().flatten().map(str::to_owned));
                Row::new(["module", module.name.as_str()]).value(module.symbol_status.as_deref().unwrap_or("symbols unstated")).facts(facts)
            });
            Ok(rows.collect())
        }
        Subject::Sources => {
            let Selected { debuggee, index: _, thread: _ } = selected?;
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
            let Selected { debuggee, index: _, thread: _ } = selected?;
            let answer = debuggee.connection.request::<requests::Source>(SourceArguments { source: None, source_reference: reference }).await?;
            let lines = iter::zip(1_u64.., answer.content.lines()).map(|(number, line)| Row::new([number]).value(line));
            Ok(iter::once(Row::new(["source".to_owned(), format!("ref {reference}")]).facts(answer.mime_type)).chain(lines).collect())
        }
        Subject::Exception { thread } => {
            let Selected { debuggee, index: _, thread: stopped } = selected?;
            let thread_id = thread.or(stopped).ok_or(DerangError::Thread)?;
            Ok(thrown_rows(&debuggee.connection.request::<Thrown>(ExceptionInfoArguments { thread_id }).await?))
        }
    }
}

pub(crate) async fn evaluate(session: &Core, Evaluate { session: _, expression, frame, thread, program, form }: Evaluate) -> Result<Vec<Row>, DerangError> {
    let Selected { debuggee, index, thread: stopped } = current(session, program)?;
    let thread = thread.or(stopped);
    let framed = (stopped.is_some() || frame.is_some()).then(|| debuggee.frame(thread, frame.unwrap_or_default()));
    let frame_id = OptionFuture::from(framed).await.transpose()?.map(|held| held.id);
    let connection = &debuggee.connection;
    let (value, kind, reference) = match form {
        Form::Set { value, reference: Some(reference) } => {
            debuggee.needs([Capability::SetVariable])?;
            rescoped(session, index, &debuggee, reference).await?;
            let set = connection.request::<requests::SetVariable>(SetVariableArguments { variables_reference: reference, name: expression, value, format: None }).await?;
            (set.value, set.type_, set.variables_reference.unwrap_or_default())
        }
        Form::Set { value, reference: None } => {
            debuggee.needs([Capability::SetExpression])?;
            let set = connection.request::<requests::SetExpression>(SetExpressionArguments { expression, value, frame_id, format: None }).await?;
            (set.value, set.type_, set.variables_reference.unwrap_or_default())
        }
        Form::Evaluated { context } => {
            let (expression, asked) = match context {
                Context::Repl => (format!("{}{expression}", session.adapter.language.profile().console), EvaluateArgumentsContext::Repl),
                Context::Watch => (expression, EvaluateArgumentsContext::Watch),
                Context::Clipboard => {
                    debuggee.needs([Capability::ClipboardContext])?;
                    (expression, EvaluateArgumentsContext::Clipboard)
                }
            };
            let answer = connection.request::<requests::Evaluate>(EvaluateArguments { expression, frame_id, line: None, column: None, source: None, context: Some(asked), format: None }).await?;
            session.update(index, |own| own.origins.entry(answer.variables_reference).or_default().extend(frame_id));
            (answer.result, answer.type_, answer.variables_reference)
        }
    };
    let result = Row::new(["result"]).value(value).facts(facts(kind.as_deref(), reference));
    Ok(iter::once(result).chain(stops::heard(session, vec!["output".to_owned()])).collect())
}

// --- [PROGRAMS]

pub(super) fn current(session: &Core, target: Option<usize>) -> Result<Selected, DerangError> {
    session.read(|held| {
        let stop = match &held.phase {
            Phase::Failed(cause) => return Err(DerangError::Failed { source: Arc::clone(cause) }),
            Phase::Exited { code } => return Err(DerangError::Exited { code: *code }),
            Phase::Detached => return Err(DerangError::Detached),
            Phase::Stopped(stop) => Some(stop),
            Phase::Starting | Phase::Running => None,
        };
        let lead = stop.and_then(|stop| stop.focus(None)).map(|halt| halt.program);
        let index = target.or(lead).or_else(|| held.debuggees.iter().rposition(|debuggee| !debuggee.connection.is_closed())).unwrap_or_default();
        let debuggee = held.debuggees.get(index).cloned().ok_or(Fault::Program { index })?;
        Ok(Selected { debuggee, index, thread: stop.and_then(|stop| stop.focus(Some(index))).and_then(|halt| halt.event.thread_id) })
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

pub(super) fn variable(label: &str, value: &Variable) -> Row {
    Row::new([label, value.name.as_str()]).value(&value.value).facts(facts(value.type_.as_deref(), value.variables_reference))
}

pub(super) fn thrown_rows(thrown: &Thrown) -> Vec<Row> {
    let traced = |details: &ExceptionDetails| -> Vec<Row> {
        let lines = details.stack_trace.as_deref().into_iter().flat_map(str::lines).flat_map(|line| line.split("\\n")).map(str::trim);
        lines.filter(|line| !line.is_empty()).map(|line| Row::new(["trace"]).value(line).cut(1)).collect()
    };
    let details = thrown.details.as_ref();
    let stated = iter::chain(&thrown.description, details.and_then(|held| held.message.as_ref())).chain(details.and_then(|held| held.type_name.as_ref()));
    let head = Row::new(["exception"]).value(&thrown.exception_id).facts(stated.unique());
    let inner = details.and_then(|held| held.inner_exception.as_deref()).into_iter().flatten();
    let causes = inner.map(|cause| Row::new(["inner"]).value(cause.type_name.as_deref().unwrap_or("exception")).facts(&cause.message).rows(traced(cause)));
    iter::once(head).chain(details.into_iter().flat_map(traced)).chain(causes).collect()
}

fn facts(kind: Option<&str>, reference: u64) -> impl Iterator<Item = String> {
    let kind = kind.filter(|kind| !kind.is_empty()).map(|kind| format!("type {kind}"));
    iter::chain(kind, (reference > 0).then(|| format!("ref {reference}")))
}
