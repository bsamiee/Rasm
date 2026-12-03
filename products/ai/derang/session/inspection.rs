use core::iter;
use std::sync::Arc;

use dap_types::{
    EvaluateArguments, EvaluateArgumentsContext, ExceptionDetails, ExceptionInfoArguments, LoadedSourcesArguments, Module, Scope, ScopePresentationHint, ScopesArguments, SetExpressionArguments,
    SetVariableArguments, SourceArguments, ThreadsArgument, Variable, VariablesArguments, requests,
};
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use rasm_mcp::Row;
use serde::{Deserialize, Serialize};

use super::{Capability, Core, Phase, Program, stops};
use crate::tools::{Context, Evaluate, Form, Read, Subject};
use crate::{DerangError, Fault, Retry};

// --- [MODELS] --------------------------------------------------------------------------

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
            let printed = session.printed(since, false);
            let dropped = printed.dropped.then(|| Row::new(["dropped"]).value("older lines left the kept window"));
            Ok(printed.lines.into_iter().map(|line| Row::new(["output"]).value(line)).chain([Row::new(["next"]).value(printed.next)]).chain(dropped).collect())
        }
        Subject::Frames { thread, start, count } => {
            let ((program, _, stopped), start) = (selected?, start.unwrap_or_default());
            let (frames, total) = program.frames(thread.or(stopped), start, count).await?;
            Ok(stops::framed(session, &frames, total, start, frames.len()))
        }
        Subject::Scopes { thread, frame, scope } => {
            let (program, index, stopped) = selected?;
            let frame_id = program.frame(thread.or(stopped), frame).await?.id;
            let scopes = scopes(session, index, &program, frame_id).await?;
            let chosen = scopes.iter().filter(|held| scope.as_ref().is_none_or(|name| &held.name == name)).collect_vec();
            if let (Some(name), []) = (scope.as_ref(), chosen.as_slice()) {
                return Err(Retry::Scope { name: name.clone(), held: scopes.iter().map(|held| held.name.clone()).collect() }.into());
            }
            let read = stream::iter(chosen.into_iter().enumerate()).then(async |(position, held)| {
                let deferred = held.expensive || held.presentation_hint == Some(ScopePresentationHint::Registers) || held.variables_reference == 0 || (scope.is_none() && position > 0);
                let values = OptionFuture::from((!deferred).then(|| variables(session, index, &program, held.variables_reference, None, None))).await.transpose()?.unwrap_or_default();
                let facts = iter::once(format!("ref {}", held.variables_reference)).chain(deferred.then(|| "read by its ref".to_owned()));
                Ok::<_, DerangError>(Row::new(["scope", held.name.as_str()]).facts(facts).rows(values.iter().map(|value| variable(&held.name.to_lowercase(), value))))
            });
            Ok(iter::once(Row::new(["frame"]).value(frame)).chain(read.try_collect::<Vec<_>>().await?).collect())
        }
        Subject::Value { reference, start, count } => {
            let (program, index, _) = selected?;
            rescoped(session, index, &program, reference).await?;
            Ok(variables(session, index, &program, reference, start, count).await?.iter().map(|value| variable("value", value)).collect())
        }
        Subject::Threads => {
            let (program, index, stopped) = selected?;
            let threads = program.connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads;
            session.update(index, |own| own.threads = threads.iter().map(|held| held.id).collect());
            Ok(threads.into_iter().map(|held| Row::new(["thread".to_owned(), held.id.to_string()]).value(held.name).facts((Some(held.id) == stopped).then_some("stopped"))).collect())
        }
        Subject::Modules { start, count } => {
            let (program, _, _) = selected?;
            let listed = session.modules(&program).await?;
            Ok(listed.iter().skip(start.unwrap_or_default().saturating_cast()).take(count.map_or(usize::MAX, u64::saturating_cast)).map(module).collect())
        }
        Subject::Sources => {
            let (program, _, _) = selected?;
            program.needs([Capability::LoadedSources])?;
            let sources = program.connection.request::<requests::LoadedSources>(LoadedSourcesArguments {}).await?.sources;
            let none = sources.is_empty().then(|| Row::new(["sources"]).value("none"));
            let rows = sources.into_iter().map(|source| {
                let reference = source.source_reference.filter(|reference| *reference > 0).map(|reference| format!("ref {reference}"));
                let shown = source.path.clone().or_else(|| source.name.clone());
                Row::new(["source"]).value(shown.as_deref().unwrap_or("unnamed")).facts(iter::chain(source.name.filter(|_| source.path.is_some()), reference).chain(source.origin))
            });
            Ok(rows.chain(none).collect())
        }
        Subject::Source { reference } => {
            let (program, _, _) = selected?;
            let answer = program.connection.request::<requests::Source>(SourceArguments { source: None, source_reference: reference }).await?;
            let lines = iter::zip(1_u64.., answer.content.lines()).map(|(number, line)| Row::new([number]).value(line));
            Ok(iter::once(Row::new(["source".to_owned(), format!("ref {reference}")]).facts(answer.mime_type)).chain(lines).collect())
        }
        Subject::Exception { thread } => {
            let (program, _, stopped) = selected?;
            let thread_id = thread.or(stopped).ok_or(DerangError::Thread)?;
            Ok(thrown_rows(&program.connection.request::<Thrown>(ExceptionInfoArguments { thread_id }).await?))
        }
    }
}

pub(crate) async fn evaluate(session: &Core, Evaluate { session: _, expression, frame, thread, program, form }: Evaluate) -> Result<Vec<Row>, DerangError> {
    let (program, index, stopped) = current(session, program)?;
    let thread = thread.or(stopped);
    let framed = (stopped.is_some() || frame.is_some()).then(|| program.frame(thread, frame.unwrap_or_default()));
    let frame_id = OptionFuture::from(framed).await.transpose()?.map(|held| held.id);
    let (connection, mark) = (&program.connection, session.output.with_mut(|output| output.next));
    let (value, kind, reference, memory, console) = match form {
        Form::Set { value, reference: Some(reference) } => {
            program.needs([Capability::SetVariable])?;
            rescoped(session, index, &program, reference).await?;
            let set = connection.request::<requests::SetVariable>(SetVariableArguments { variables_reference: reference, name: expression, value, format: None }).await?;
            (set.value, set.type_, set.variables_reference.unwrap_or_default(), set.memory_reference, false)
        }
        Form::Set { value, reference: None } => {
            program.needs([Capability::SetExpression])?;
            let set = connection.request::<requests::SetExpression>(SetExpressionArguments { expression, value, frame_id, format: None }).await?;
            (set.value, set.type_, set.variables_reference.unwrap_or_default(), set.memory_reference, false)
        }
        Form::Evaluated { context } => {
            let (expression, asked) = match context {
                Context::Repl => (format!("{}{expression}", session.adapter.language.profile().console), EvaluateArgumentsContext::Repl),
                Context::Watch => (expression, EvaluateArgumentsContext::Watch),
                Context::Clipboard => {
                    program.needs([Capability::ClipboardContext])?;
                    (expression, EvaluateArgumentsContext::Clipboard)
                }
            };
            let answer = connection.request::<requests::Evaluate>(EvaluateArguments { expression, frame_id, line: None, column: None, source: None, context: Some(asked), format: None }).await?;
            session.update(index, |own| own.origins.entry(answer.variables_reference).or_default().extend(frame_id));
            (answer.result, answer.type_, answer.variables_reference, answer.memory_reference, context == Context::Repl)
        }
    };
    let printed = session.printed(mark, !console).lines.into_iter().map(|line| Row::new(["printed"]).value(line));
    Ok(iter::once(Row::new(["result"]).value(value).facts(facts(kind.as_deref(), reference, memory.as_deref()))).chain(printed).collect())
}

// --- [PROGRAMS]

pub(super) fn current(session: &Core, target: Option<usize>) -> Result<(Program, usize, Option<i64>), DerangError> {
    let held = session.state.borrow();
    let stop = match &held.phase {
        Phase::Failed(cause) => return Err(DerangError::Failed { source: Arc::clone(cause) }),
        Phase::Exited { code } => return Err(DerangError::Exited { code: *code }),
        Phase::Detached => return Err(DerangError::Detached),
        Phase::Stopped(stop) => Some(stop),
        Phase::Starting | Phase::Running => None,
    };
    let index = target.or_else(|| stop.map(|stop| stop.program)).or_else(|| held.programs.iter().rposition(|program| !program.connection.is_closed())).unwrap_or_default();
    let program = held.programs.get(index).cloned().ok_or(Fault::Program { index })?;
    Ok((program, index, stop.filter(|stop| stop.program == index).and_then(|stop| stop.event.thread_id)))
}

pub(super) async fn scopes(session: &Core, index: usize, program: &Program, frame_id: u64) -> Result<Vec<Scope>, DerangError> {
    let scopes = program.connection.request::<requests::Scopes>(ScopesArguments { frame_id }).await?.scopes;
    session.update(index, |own| scopes.iter().for_each(|scope| own.origins.entry(scope.variables_reference).or_default().extend([frame_id])));
    Ok(scopes)
}

pub(super) async fn variables(session: &Core, index: usize, program: &Program, reference: u64, start: Option<u64>, count: Option<u64>) -> Result<Vec<Variable>, DerangError> {
    let listed = program.connection.request::<requests::Variables>(VariablesArguments { variables_reference: reference, filter: None, start, count, format: None }).await?.variables;
    session.update(index, |own| {
        let frames = own.origins.get(&reference).cloned().unwrap_or_default();
        listed.iter().filter(|value| value.variables_reference > 0).for_each(|value| own.origins.entry(value.variables_reference).or_default().extend(&frames));
    });
    Ok(listed)
}

async fn rescoped(session: &Core, index: usize, program: &Program, reference: u64) -> Result<(), DerangError> {
    let frames = program.origins.get(&reference).cloned().unwrap_or_default();
    let frame_id = match &frames.iter().copied().collect_vec() {
        [only] => *only,
        [] => return Err(DerangError::Expired { reference }),
        [_, _, ..] => return Err(Retry::Shared { reference, frames: frames.len() }.into()),
    };
    scopes(session, index, program, frame_id).await.map(drop)
}

// --- [ROWS]

pub(super) fn variable(label: &str, value: &Variable) -> Row {
    Row::new([label, value.name.as_str()]).value(&value.value).facts(facts(value.type_.as_deref(), value.variables_reference, value.memory_reference.as_deref()))
}

pub(super) fn module(module: &Module) -> Row {
    let flags = [module.is_optimized.filter(|on| *on).map(|_| "optimized"), module.is_user_code.filter(|on| *on).map(|_| "user code")];
    let facts = iter::chain(&module.symbol_file_path, &module.path).cloned().chain(module.version.clone()).chain(flags.into_iter().flatten().map(str::to_owned));
    Row::new(["module", module.name.as_str()]).value(module.symbol_status.as_deref().unwrap_or("symbols unstated")).facts(facts)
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

fn facts(kind: Option<&str>, reference: u64, memory: Option<&str>) -> impl Iterator<Item = String> {
    let kind = kind.filter(|kind| !kind.is_empty()).map(|kind| format!("type {kind}"));
    iter::chain(kind, (reference > 0).then(|| format!("ref {reference}"))).chain(memory.map(|memory| format!("memory {memory}")))
}
