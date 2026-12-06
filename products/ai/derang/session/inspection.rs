use core::iter;
use core::num::NonZero;
use core::pin::pin;
use std::sync::Arc;

use dap_types::{
    Capabilities, EvaluateArguments, EvaluateArgumentsContext, ExceptionDetails, ExceptionInfoArguments, LoadedSourcesArguments, ModulesArguments, Scope, ScopePresentationHint, ScopesArguments,
    SetExpressionArguments, SetVariableArguments, Source, SourceArguments, StackFrame, StoppedEventReason, ThreadsArgument, Variable, VariablesArguments, VariablesArgumentsFilter, requests,
};
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use rasm_mcp::{Call, Row};
use serde::{Deserialize, Serialize};

use super::{Core, Debuggee, Phase, Stop, stops, wire_name};
use crate::adapter::Liveness;
use crate::tools::{Context, Derang, Evaluate, Form, Read, Subject, Thread};
use crate::{DerangError, Fault};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Selection {
    pub(super) debuggee: Debuggee,
    pub(super) index: usize,
    pub(super) thread: Option<i64>,
    frames: Vec<StackFrame>,
    pub(super) stops: Vec<Stop>,
}

impl Selection {
    async fn frame(&self, thread: Option<i64>, frame: usize) -> Result<StackFrame, DerangError> {
        match self.frames.get(frame).filter(|_| thread == self.thread) {
            Some(held) => Ok(held.clone()),
            None => self.debuggee.frame(thread, frame).await,
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub(super) struct Container {
    reference: u64,
    indexed: Option<u64> = None,
    named: Option<u64> = None,
}

impl From<&Variable> for Container {
    fn from(value: &Variable) -> Self { Self { reference: value.variables_reference, indexed: value.indexed_variables, named: value.named_variables } }
}

impl From<&Scope> for Container {
    fn from(value: &Scope) -> Self { Self { reference: value.variables_reference, indexed: value.indexed_variables, named: value.named_variables } }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ExceptionInfo {
    exception_id: String,
    description: Option<String>,
    details: Option<ExceptionDetails>,
}

impl requests::Request for ExceptionInfo {
    type Arguments = ExceptionInfoArguments;
    type Response = Self;

    const COMMAND: &'static str = requests::ExceptionInfo::COMMAND;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

pub(crate) async fn read(session: &Core, Read { of, program: target, .. }: Read) -> Result<Vec<Row>, DerangError> {
    async fn values(
        session: &Core,
        selection: &Selection,
        container: Container,
        start: u64,
        count: Option<u64>,
        depth: Option<NonZero<u8>>,
        whole: Option<&Evaluate>,
    ) -> Result<Vec<Row>, DerangError> {
        let (listed, end, total) = variables(&selection.debuggee, container, start, count).await?;
        keep_containers(session, selection.index, listed.iter().map(Container::from));
        let read = stream::iter(listed.into_iter().enumerate()).then(async |(position, value)| {
            let row = variable("value", position, &value, whole);
            let Some(deeper) = depth.and_then(|depth| NonZero::new(depth.get().saturating_sub(1))).filter(|_| value.variables_reference > 0) else {
                return Ok(row);
            };
            Ok::<_, DerangError>(row.rows(Box::pin(values(session, selection, Container::from(&value), 0, None, Some(deeper), whole)).await?))
        });
        let more = total.checked_sub(end).filter(|more| *more > 0).map(|more| {
            let of = Subject::Value { reference: container.reference, start: Some(end), count, depth };
            Row::new(["value"]).value(format!("{more} more")).call(Call::new(Derang::read_tool_attr, &Read { session: session.id, of, program: Some(selection.index) }))
        });
        Ok(read.try_collect::<Vec<_>>().await?.into_iter().chain(more).collect())
    }
    let live = match of {
        Subject::Modules { .. } | Subject::Output { .. } => false,
        Subject::Frames { .. } | Subject::Scopes { .. } | Subject::Value { .. } | Subject::Threads | Subject::Sources | Subject::Source { .. } | Subject::Exception { .. } => true,
    };
    let selection = current(session, target, live)?;
    let debuggee = &selection.debuggee;
    let next = |subject: Subject| Call::new(Derang::read_tool_attr, &Read { session: session.id, of: subject, program: Some(selection.index) });
    let (rows, tail): (Vec<Row>, Row) = match of {
        Subject::Output { since } => {
            let (first_program, mut page) = (session.first_program(), Row::default());
            session.state.send_modify(|held| {
                held.output.flush();
                let lines = held.output.lines.iter().filter(|line| line.index >= since).map(|line| (line.index.saturating_add(1), line.row(first_program)));
                let dropped = held.output.lines.front().map(|first| first.index.saturating_sub(since)).filter(|dropped| *dropped > 0);
                let output = Row::new(["output"]).facts(dropped.map(|dropped| format!("{dropped} older lines dropped")));
                let (output, cursor) = output.page(lines, |cursor| next(Subject::Output { since: cursor.copied().unwrap_or(held.output.next) }));
                held.seen.output = held.seen.output.max(cursor.unwrap_or(held.output.next));
                page = if cursor.is_some() { output } else { output.value("none") };
            });
            return Ok(vec![page]);
        }
        Subject::Frames { thread, start, count } => {
            let threads = match (thread, selection.thread) {
                (Some(Thread::Id(asked)), _) | (None, Some(asked)) => vec![asked],
                (Some(Thread::All), _) if !selection.stops.is_empty() => {
                    let listed = debuggee.connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads;
                    listed.into_iter().map(|listed| listed.id).filter(|&id| selection.stops.iter().any(|stop| stop.holds(id))).collect()
                }
                (Some(Thread::All), _) | (None, None) => {
                    return Ok(vec![session.read(|state| stops::phase_row(session, state))]);
                }
            };
            let start = start.unwrap_or_default();
            let read = stream::iter(threads).then(async |id| {
                let (frames, total) = debuggee.frames(Some(id), start, count).await?;
                let end = start.saturating_add(frames.len().saturating_cast());
                let resolve_frames = stops::resolve_frames(session, frames).await?;
                let rows = iter::zip(start.., &resolve_frames).map(|(position, held)| stops::frame_row(position, held, &debuggee.modules));
                let rows = rows.chain(stops::more_frames(session, end, total.unwrap_or(end), Some(id), Some(selection.index)));
                Ok::<_, DerangError>(match thread {
                    Some(Thread::All) => vec![Row::new([format!("thread {id}")]).rows(rows)],
                    Some(Thread::Id(_)) | None => rows.collect(),
                })
            });
            (read.try_collect::<Vec<_>>().await?.into_iter().flatten().collect(), Row::new(["frames"]))
        }
        Subject::Scopes { thread, frame, scope } => {
            let thread = thread.or(selection.thread);
            let scopes = debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id: selection.frame(thread, frame).await?.id }).await?.scopes;
            let named = scopes.iter().filter(|held| scope.as_ref().is_none_or(|name| &held.name == name)).collect_vec();
            if let Some(given) = scope.as_ref().filter(|_| named.is_empty()) {
                return Err(Fault::Absent { given: given.clone(), held: scopes.iter().map(|held| held.name.clone()).collect() }.into());
            }
            let shown = locals(&scopes);
            let form = Form::Evaluated { context: Context::Clipboard };
            let whole = Evaluate { session: session.id, expression: String::new(), frame: Some(frame), thread, program: Some(selection.index), form };
            let whole = (debuggee.capabilities.supports_clipboard_context == Some(true)).then_some(&whole);
            let read = stream::iter(named).then(async |held| {
                let row = Row::new(["scope", held.name.as_str()]).facts(facts(None, held.variables_reference));
                match (held.variables_reference, scope.is_some() || shown.contains(&held)) {
                    (0, _) => Ok::<_, DerangError>(row),
                    (_, false) => Ok(row.call(next(Subject::Scopes { thread, frame, scope: Some(held.name.clone()) }))),
                    (_, true) => Ok(row.rows(values(session, &selection, Container::from(held), 0, None, None, whole).await?)),
                }
            });
            (read.try_collect().await?, Row::new(["scopes"]))
        }
        Subject::Value { reference, start, count, depth } => {
            let container = session.read(|held| held.containers.get(&(selection.index, reference)).copied()).unwrap_or(Container { reference, .. });
            let rows = values(session, &selection, container, start.unwrap_or_default(), count, depth, None).await?;
            let tail = Row { call: rows.is_empty().then(|| next(Subject::Scopes { .. })), ..Row::new(["value"]) };
            (rows, tail)
        }
        Subject::Threads => {
            let debuggees = session.read(|state| state.debuggees.clone()).into_iter().enumerate().skip(session.first_program());
            let read = stream::iter(debuggees.filter(|(program, _)| target.is_none_or(|asked| *program == asked))).then(async |(program, held)| {
                let stopped = session.read(|state| state.phase.stops().into_iter().flat_map(NEVec::iter).filter(|stop| stop.program == program).cloned().collect_vec());
                let answered = held.connection.request::<requests::Threads>(ThreadsArgument {}).await;
                let threads = match answered.map(|answer| Some(answer.threads.into_iter().map(|listed| (listed.id, Some(listed.name))).collect_vec())) {
                    Err(DerangError::Fault(Fault::Refused { .. })) => Some(held.threads.iter().map(|id| (*id, None)).collect()),
                    Err(DerangError::Died { .. }) => None,
                    answered => answered?,
                };
                let liveness = threads.as_ref().map_or(Liveness::Gone, |_| if stopped.is_empty() { Liveness::Running } else { Liveness::Stopped });
                let rows = threads.into_iter().flatten().map(|(id, name)| {
                    let stopped_here = stopped.iter().any(|stop| stop.holds(id));
                    let reason = stopped.iter().find(|stop| stop.holds(id) && stop.event.thread_id == Some(id)).map(|stop| wire_name(&stop.event.reason));
                    let reason = stopped_here.then(|| iter::chain(["stopped"], reason.as_deref()).join(", "));
                    Row { value: name, ..Row::new([format!("thread {id}")]).facts(reason) }
                });
                Ok::<_, DerangError>(Row::new([format!("program {program}")]).value(liveness).rows(rows))
            });
            (read.try_collect().await?, Row::new(["threads"]))
        }
        Subject::Modules { name } => {
            let served = debuggee.capabilities.supports_modules_request == Some(true) && !debuggee.connection.is_closed();
            let asked = served.then(|| debuggee.connection.request::<requests::Modules>(ModulesArguments { start_module: None, module_count: None }));
            let listed = OptionFuture::from(asked).await.transpose()?.map_or_else(|| debuggee.modules.clone(), |answer| answer.modules);
            let rows = listed.into_iter().filter(|module| name.as_ref().is_none_or(|name| module.name.contains(name.as_str()))).map(|module| {
                let files = [module.symbol_file_path.map(|path| format!("symbols {path}")), module.path.map(|path| format!("path {path}")), module.version];
                let flags = [module.is_optimized.filter(|on| *on).map(|_| "optimized".to_owned()), module.is_user_code.filter(|on| *on).map(|_| "user code".to_owned())];
                Row { value: module.symbol_status, ..Row::new(["module", module.name.as_str()]).facts(iter::chain(files, flags).flatten()) }
            });
            (rows.collect(), Row::new(["modules"]))
        }
        Subject::Sources => {
            debuggee.require(&Capabilities { supports_loaded_sources_request: Some(true), ..Capabilities::default() })?;
            let sources = debuggee.connection.request::<requests::LoadedSources>(LoadedSourcesArguments {}).await?.sources;
            let rows = sources.into_iter().map(|source| Row { value: source.path.or(source.name), ..Row::new(["source"]).facts(facts(None, source.source_reference.unwrap_or_default())) });
            (rows.collect(), Row::new(["sources"]))
        }
        Subject::Source { reference } => {
            let source = Source { name: None, path: None, source_reference: Some(reference), presentation_hint: None, origin: None, sources: None, adapter_data: None, checksums: None };
            let answer = debuggee.connection.request::<requests::Source>(SourceArguments { source: Some(source), source_reference: reference }).await?;
            let rows = iter::zip(1_u64.., answer.content.lines()).map(|(number, line)| Row::new([number]).value(line));
            (rows.collect(), Row::new(["source"]))
        }
        Subject::Exception { thread } => {
            let thrown = selection.stops.iter().find(|stop| stop.event.reason == StoppedEventReason::Exception && stop.event.thread_id.is_some_and(|id| stop.holds(id)));
            let thread_id = thread.or_else(|| thrown.and_then(|stop| stop.event.thread_id)).ok_or(DerangError::Unthrown)?;
            let answer = debuggee.connection.request::<ExceptionInfo>(ExceptionInfoArguments { thread_id }).await?;
            let form = Form::Evaluated { context: Context::Watch };
            let watched = Evaluate { session: session.id, expression: String::new(), frame: None, thread: Some(thread_id), program: Some(selection.index), form };
            (exception_rows(&answer, &watched), Row::new(["exception"]))
        }
    };
    let tail = if rows.is_empty() { tail.value("none") } else { tail };
    Ok(rows.into_iter().chain(Some(tail).filter(|row| row.value.is_some() || row.call.is_some())).collect())
}

pub(crate) async fn evaluate(session: &Core, Evaluate { expression, frame, thread, program, form, .. }: Evaluate) -> Result<Vec<Row>, DerangError> {
    let selection = current(session, program, true)?;
    let thread = thread.or(selection.thread);
    let framed = (thread.is_some() || frame.is_some()).then(|| selection.frame(thread, frame.unwrap_or_default()));
    let frame_id = OptionFuture::from(framed).await.transpose()?.map(|held| held.id);
    let debuggee = &selection.debuggee;
    let asked = async |text: String, context: EvaluateArgumentsContext| {
        let arguments = EvaluateArguments { expression: text, frame_id, line: None, column: None, source: None, context: Some(context), format: None };
        debuggee
            .connection
            .request::<requests::Evaluate>(arguments)
            .await
            .map(|answer| (answer.result, answer.type_, Container { reference: answer.variables_reference, indexed: answer.indexed_variables, named: answer.named_variables }))
    };
    let (value, kind, container) = match form {
        Form::Evaluated { context: Context::Watch } => asked(expression, EvaluateArgumentsContext::Watch).await?,
        Form::Evaluated { context: Context::Clipboard } => {
            debuggee.require(&Capabilities { supports_clipboard_context: Some(true), ..Capabilities::default() })?;
            asked(expression, EvaluateArgumentsContext::Clipboard).await?
        }
        Form::Evaluated { context: Context::Repl } => {
            OptionFuture::from(frame_id.map(|frame_id| debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id }))).await.transpose()?;
            let answer = asked(format!("{}{expression}", session.adapter.language.profile().console), EvaluateArgumentsContext::Repl).await?;
            match debuggee.connection.request::<requests::Threads>(ThreadsArgument {}).await.map(drop) {
                Err(DerangError::Fault(Fault::Refused { .. })) => {}
                fenced => fenced?,
            }
            answer
        }
        Form::Set { value, reference: None } if debuggee.capabilities.supports_set_expression == Some(true) => {
            let set = debuggee.connection.request::<requests::SetExpression>(SetExpressionArguments { expression, value, frame_id, format: None }).await?;
            (set.value, set.type_, Container { reference: set.variables_reference.unwrap_or_default(), indexed: set.indexed_variables, named: set.named_variables })
        }
        Form::Set { value, reference } => {
            let holder = if let Some(reference) = reference {
                reference
            } else {
                let scopes = debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id: frame_id.ok_or(DerangError::Thread)? }).await?.scopes;
                let holding = stream::iter(scopes.into_iter().filter(|scope| scope.variables_reference > 0).map(Ok)).try_filter_map(async |scope: Scope| {
                    let (listed, ..) = variables(debuggee, Container::from(&scope), 0, None).await?;
                    Ok::<_, DerangError>(listed.iter().any(|held| held.name == expression).then_some(scope.variables_reference))
                });
                let wanted = Capabilities { supports_set_expression: Some(true), ..Capabilities::default() };
                pin!(holding).try_next().await?.ok_or_else(|| Fault::Undeclared { wanted: Box::new(wanted) })?
            };
            let set = debuggee.connection.request::<requests::SetVariable>(SetVariableArguments { variables_reference: holder, name: expression, value, format: None }).await?;
            (set.value, set.type_, Container { reference: set.variables_reference.unwrap_or_default(), indexed: set.indexed_variables, named: set.named_variables })
        }
    };
    keep_containers(session, selection.index, [container]);
    let result = Row::new(["result"]).value(if value.is_empty() { "none" } else { &value }).facts(facts(kind.as_deref(), container.reference));
    Ok(iter::once(result).chain(stops::take_output(session, vec!["output".to_owned()])).collect())
}

// --- [PROGRAMS]

pub(super) fn current(session: &Core, target: Option<usize>, live: bool) -> Result<Selection, DerangError> {
    session.read(|held| {
        match &held.phase {
            Phase::Failed(cause) if live => {
                return Err(DerangError::Failed { source: Arc::clone(cause) });
            }
            Phase::Exited { code } if live => return Err(DerangError::Exited { code: *code }),
            Phase::Detached if live => return Err(DerangError::Detached),
            Phase::Starting | Phase::Running | Phase::Stopped(_) | Phase::Failed(_) | Phase::Exited { .. } | Phase::Detached => {}
        }
        let lead = held.phase.focus(None).map(|stop| stop.program);
        let first = session.first_program();
        let available = || held.debuggees.iter().enumerate().skip(first).rfind(|(_, debuggee)| !debuggee.connection.is_closed()).map(|(index, _)| index);
        let index = target.or(lead).or_else(available).unwrap_or(first);
        if index < first {
            return Err(Fault::Program { index }.into());
        }
        let debuggee = held.debuggees.get(index).cloned().ok_or(Fault::Program { index })?;
        let stop = held.phase.focus(Some(index));
        let thread = stop.and_then(|stop| stop.thread(&debuggee.threads));
        let frames = held.seen.previous.as_ref().zip(stop).and_then(|(visited, stop)| visited.frames_at(stop, thread)).unwrap_or_default();
        let stops = held.phase.stops().into_iter().flat_map(NEVec::iter).filter(|other| other.program == index).cloned().collect();
        Ok(Selection { debuggee, index, thread, frames, stops })
    })
}

pub(super) async fn variables(debuggee: &Debuggee, container: Container, start: u64, count: Option<u64>) -> Result<(Vec<Variable>, u64, u64), DerangError> {
    const ELEMENTS: u64 = 100;
    let listed = async |filter: Option<VariablesArgumentsFilter>, offset: Option<u64>, page: Option<u64>| {
        let asked = VariablesArguments { variables_reference: container.reference, filter, start: offset, count: page, format: None };
        Ok::<_, DerangError>(debuggee.connection.request::<requests::Variables>(asked).await?.variables)
    };
    let end = |total: u64, default: Option<u64>| match count.or(default) {
        None | Some(0) => total,
        Some(count) => start.saturating_add(count).min(total),
    };
    match container.indexed {
        None => {
            let listed = listed(None, None, None).await?;
            let total = listed.len().saturating_cast();
            let end = end(total, None);
            Ok((listed.into_iter().skip(start.saturating_cast()).take(end.saturating_sub(start).saturating_cast()).collect(), end, total))
        }
        Some(indexed) => {
            let end = end(indexed, Some(ELEMENTS));
            let named = container.named.filter(|&named| named > 0 && start == 0).map(|_| listed(Some(VariablesArgumentsFilter::Named), None, None));
            let elements = Some(end.saturating_sub(start)).filter(|&page| page > 0).map(|page| listed(Some(VariablesArgumentsFilter::Indexed), Some(start), Some(page)));
            let (named, elements) = (OptionFuture::from(named).await.transpose()?, OptionFuture::from(elements).await.transpose()?);
            Ok((iter::chain(named, elements).flatten().collect(), end, indexed))
        }
    }
}

pub(super) fn keep_containers(session: &Core, program: usize, shown: impl IntoIterator<Item = Container>) {
    let indexed = shown.into_iter().filter(|container| container.indexed.is_some()).map(|container| ((program, container.reference), container));
    session.state.send_if_modified(|held| {
        held.containers.extend(indexed);
        false
    });
}

pub(super) fn locals(scopes: &[Scope]) -> Vec<&Scope> {
    let usable = scopes.iter().filter(|scope| scope.variables_reference > 0);
    let (hinted, plain): (Vec<_>, Vec<_>) = usable.partition(|scope| matches!(scope.presentation_hint, Some(ScopePresentationHint::Locals | ScopePresentationHint::Arguments)));
    if hinted.is_empty() { plain.into_iter().filter(|scope| scope.presentation_hint.is_none()).take(1).collect() } else { hinted }
}

// --- [ROWS]

pub(super) fn variable(label: &str, position: usize, value: &Variable, whole: Option<&Evaluate>) -> Row {
    const WIDTH: usize = 400;
    let name = if value.name.is_empty() { &format!("<{position}>") } else { &value.name };
    let length = value.value.chars().count();
    let cut = (length > WIDTH).then(|| format!("cut at {WIDTH} of {length} characters"));
    let call = whole.zip(value.evaluate_name.as_deref()).filter(|_| length > WIDTH).map(|(whole, expression)| whole.call(expression));
    let shown = value.value.chars().take(WIDTH).format("");
    Row { call, ..Row::new([label, name]).value(shown).facts(facts(value.type_.as_deref(), value.variables_reference).chain(cut)) }
}

pub(super) fn exception_rows(thrown: &ExceptionInfo, watched: &Evaluate) -> Vec<Row> {
    let trace = |held: &ExceptionDetails| {
        let lines = held.stack_trace.iter().flat_map(|trace| trace.lines()).filter(|line| !line.trim().is_empty());
        lines.map(|line| Row::new(["trace"]).value(line).cut(1)).collect_vec()
    };
    let details = thrown.details.as_ref();
    let kind = details.and_then(|held| held.type_name.as_ref()).unwrap_or(&thrown.exception_id);
    let message = details.and_then(|held| held.message.as_ref()).or(thrown.description.as_ref());
    let head = Row { call: details.and_then(|held| held.evaluate_name.as_deref()).map(|expression| watched.call(expression)), ..Row::new(["exception"]).value(kind).facts(message) };
    let levels = iter::successors(details.map(|held| vec![held]), |level| Some(level.iter().flat_map(|held| held.inner_exception.iter().flatten()).collect_vec()).filter(|inner| !inner.is_empty()));
    let causes = levels.skip(1).flatten().map(|cause| Row { value: cause.type_name.clone(), ..Row::new(["inner"]).facts(&cause.message).rows(trace(cause)) });
    iter::once(head.rows(details.map_or_default(trace))).chain(causes).collect()
}

fn facts(kind: Option<&str>, reference: u64) -> impl Iterator<Item = String> {
    let kind = kind.filter(|kind| !kind.is_empty()).map(|kind| format!("type {kind}"));
    iter::chain(kind, (reference > 0).then(|| format!("ref {reference}")))
}
