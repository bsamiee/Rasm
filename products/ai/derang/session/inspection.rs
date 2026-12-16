use core::future::ready;
use core::iter;
use core::num::NonZero;
use core::pin::pin;
use std::collections::BTreeSet;

use dap_types::{
    Capabilities, EvaluateArguments, EvaluateArgumentsContext, ExceptionDetails, ExceptionInfoArguments, LoadedSourcesArguments, ModulesArguments, Scope, ScopePresentationHint, ScopesArguments,
    SetExpressionArguments, SetVariableArguments, Source, SourceArguments, StackFrame, StoppedEventReason, ThreadsArgument, Variable, VariablesArguments, VariablesArgumentsFilter, requests,
};
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use nonempty_collections::NEVec;
use rasm_mcp::{Call, Row};
use serde::{Deserialize, Serialize};

use super::{Core, Debuggee, Phase, Stop, stops, wire_name};
use crate::adapter::Liveness;
use crate::tools::{Context, Derang, Evaluate, Form, Read, Subject, Thread};
use crate::{DerangError, Fault};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(super) enum Demand {
    Live,
    Recorded,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Selection {
    pub(super) debuggee: Debuggee,
    pub(super) index: usize,
    pub(super) thread: Option<i64>,
    frames: Vec<StackFrame>,
    stops: Vec<Stop>,
}

impl Selection {
    pub(super) fn holds(&self, thread: i64) -> bool { self.stops.iter().any(|stop| stop.holds(thread)) }

    async fn frame_id(&self, thread: Option<i64>, frame: usize) -> Result<u64, DerangError> {
        match self.frames.get(frame).filter(|_| thread == self.thread) {
            Some(held) => Ok(held.id),
            None => Ok(self.debuggee.frame(thread, frame).await?.id),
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
        let deeper = depth.and_then(|depth| NonZero::new(depth.get().saturating_sub(1)));
        let expanding = stream::iter(&listed).then(async |value| {
            OptionFuture::from(deeper.filter(|_| value.variables_reference > 0).map(|deeper| Box::pin(values(session, selection, Container::from(value), 0, None, Some(deeper), whole))))
                .await
                .transpose()
        });
        let children = expanding.try_collect::<Vec<_>>().await?;
        let rows = iter::zip(listed.iter().enumerate(), children).map(|((position, value), nested)| variable("value", position, value, whole).rows(nested.into_iter().flatten()));
        let more = NonZero::new(total.saturating_sub(end)).map(|more| {
            let of = Subject::Value { reference: container.reference, start: Some(end), count, depth };
            Row::new(["value"]).value(format_args!("{more} more")).call(Call::new(Derang::read_tool_attr, &Read { session: session.id, of, program: Some(selection.index) }))
        });
        Ok(rows.chain(more).collect())
    }
    let demand = match of {
        Subject::Modules { .. } | Subject::Output { .. } => Demand::Recorded,
        Subject::Frames { .. } | Subject::Scopes { .. } | Subject::Value { .. } | Subject::Threads | Subject::Sources | Subject::Source { .. } | Subject::Exception { .. } => Demand::Live,
    };
    let selection = current(session, target, demand)?;
    let debuggee = &selection.debuggee;
    let next = |subject: Subject| Call::new(Derang::read_tool_attr, &Read { session: session.id, of: subject, program: Some(selection.index) });
    let evaluation = |frame, thread, context| Evaluate { session: session.id, expression: String::new(), frame, thread, program: Some(selection.index), form: Form::Evaluated { context } };
    let (rows, tail): (Vec<Row>, Row) = match of {
        Subject::Output { since } => {
            let first_program = session.first_program();
            session.state.send_modify(|held| held.output.flush());
            let (page, cursor) = session.read(|held| {
                let lines = held.output.lines.iter().filter(|line| line.index >= since).map(|line| (line.index + 1, line.row(first_program)));
                let dropped = held.output.lines.front().and_then(|first| NonZero::new(first.index.saturating_sub(since)));
                let output = Row::new(["output"]).facts(dropped.map(|dropped| format!("{dropped} older lines dropped")));
                let (output, cursor) = output.page(lines, |cursor| next(Subject::Output { since: cursor.copied().unwrap_or(held.output.next) }));
                match cursor {
                    Some(cursor) => (output, cursor),
                    None => (output.value("none"), held.output.next),
                }
            });
            session.state.send_modify(|held| held.seen.output = held.seen.output.max(cursor));
            (vec![page], Row::new(["output"]))
        }
        Subject::Frames { thread, start, count } => {
            let threads = match (thread, selection.thread) {
                (Some(Thread::Id(asked)), _) | (None, Some(asked)) => Some(vec![asked]),
                (Some(Thread::All), _) if !selection.stops.is_empty() => {
                    let listed = debuggee.connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads;
                    Some(listed.into_iter().map(|listed| listed.id).filter(|&id| selection.holds(id)).collect())
                }
                (Some(Thread::All), _) | (None, None) => None,
            };
            let start = start.unwrap_or_default();
            let stacks = stream::iter(threads.iter().flatten().copied()).then(async |id| debuggee.frames(Some(id), start, count).await.map(|(frames, total)| (id, frames, total)));
            let resolved = stacks.and_then(async |(id, frames, total)| stops::resolve_frames(session, frames).await.map(|frames| (id, frames, total)));
            let listed = resolved.try_collect::<Vec<_>>().await?;
            let traces = listed.into_iter().flat_map(|(id, frames, total)| {
                let end = start.saturating_add(frames.len().saturating_cast());
                let rows = iter::zip(start.., &frames).map(|(position, held)| stops::frame_row(position, held, &debuggee.modules));
                let rows = rows.chain(stops::more_frames(session, end, total.unwrap_or(end), Some(id), Some(selection.index)));
                match thread {
                    Some(Thread::All) => vec![Row::new([format_args!("thread {id}")]).rows(rows)],
                    Some(Thread::Id(_)) | None => rows.collect(),
                }
            });
            let rows = match threads {
                None => vec![session.read(|state| stops::phase_row(session, state))],
                Some(_) => traces.collect(),
            };
            (rows, Row::new(["frames"]))
        }
        Subject::Scopes { thread, frame, scope } => {
            let thread = thread.or(selection.thread);
            let scopes = debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id: selection.frame_id(thread, frame).await? }).await?.scopes;
            let named = scopes.iter().filter(|held| scope.as_ref().is_none_or(|name| &held.name == name)).collect_vec();
            scope.as_ref().filter(|_| named.is_empty()).map_or(Ok(()), |given| Err(Fault::Absent { given: given.clone(), held: scopes.iter().map(|held| held.name.clone()).collect() }))?;
            let shown = locals(&scopes);
            let whole = (debuggee.capabilities.supports_clipboard_context == Some(true)).then(|| evaluation(Some(frame), thread, Context::Clipboard));
            let expanding = stream::iter(&named).then(async |&held| {
                let expanded = held.variables_reference > 0 && (scope.is_some() || shown.contains(&held));
                OptionFuture::from(expanded.then_some(values(session, &selection, Container::from(held), 0, None, None, whole.as_ref()))).await.transpose()
            });
            let read = expanding.try_collect::<Vec<_>>().await?;
            let rows = iter::zip(named, read).map(|(held, nested)| {
                let row = Row::new(["scope", held.name.as_str()]).facts(facts(None, held.variables_reference));
                match (held.variables_reference, nested) {
                    (0, _) => row,
                    (_, Some(values)) => row.rows(values),
                    (_, None) => row.call(next(Subject::Scopes { thread, frame, scope: Some(held.name.clone()) })),
                }
            });
            (rows.collect(), Row::new(["scopes"]))
        }
        Subject::Value { reference, start, count, depth } => {
            let container = session.read(|held| held.containers.get(&(selection.index, reference)).copied()).unwrap_or(Container { reference, .. });
            let rows = values(session, &selection, container, start.unwrap_or_default(), count, depth, None).await?;
            let tail = Row { call: rows.is_empty().then(|| next(Subject::Scopes { .. })), ..Row::new(["value"]) };
            (rows, tail)
        }
        Subject::Threads => {
            let (debuggees, stopped) = session.read(|state| (state.debuggees.clone(), state.phase.try_as_stopped_ref().map_or_default(|stops| stops.iter().cloned().collect_vec())));
            let chosen = debuggees.into_iter().enumerate().skip(session.first_program()).filter(|&(program, _)| target.is_none_or(|asked| program == asked));
            let answered = stream::iter(chosen).then(async |(program, held)| (program, held.connection.request::<requests::Threads>(ThreadsArgument {}).await, held.threads)).collect::<Vec<_>>().await;
            let halted = stopped.iter().map(|stop| stop.program).collect::<BTreeSet<_>>();
            let programs = answered
                .into_iter()
                .map(|(program, answer, known)| {
                    let alive = if halted.contains(&program) { Liveness::Stopped } else { Liveness::Running };
                    match answer {
                        Err(DerangError::Fault(Fault::Refused { .. })) => Ok((program, alive, known.into_iter().map(Either::Left).collect_vec())),
                        Err(DerangError::Died { .. }) => Ok((program, Liveness::Gone, Vec::new())),
                        Ok(answer) => Ok((program, alive, answer.threads.into_iter().map(Either::Right).collect())),
                        Err(error) => Err(error),
                    }
                })
                .collect::<Result<Vec<_>, DerangError>>()?;
            let listed = programs.iter().flat_map(|(program, _, threads)| threads.iter().map(move |thread| (*program, thread)));
            let mut thread_rows = listed
                .map(|(program, thread)| {
                    let (id, name) = match thread {
                        Either::Left(id) => (*id, None),
                        Either::Right(named) => (named.id, Some(named.name.clone())),
                    };
                    let holding = stopped.iter().filter(|stop| stop.program == program && stop.holds(id)).collect_vec();
                    let reason = holding.iter().find(|stop| stop.event.thread_id == Some(id)).map(|stop| wire_name(&stop.event.reason));
                    (program, Row { value: name, ..Row::new([format_args!("thread {id}")]).facts((!holding.is_empty()).then_some("stopped")).facts(reason) })
                })
                .into_group_map();
            let rows = programs.into_iter().map(|(program, liveness, _)| Row::new([format_args!("program {program}")]).value(liveness).rows(thread_rows.remove(&program).into_iter().flatten()));
            (rows.collect(), Row::new(["threads"]))
        }
        Subject::Modules { name } => {
            let served = debuggee.capabilities.supports_modules_request == Some(true) && !debuggee.connection.is_closed();
            let asked = served.then(|| debuggee.connection.request::<requests::Modules>(ModulesArguments { start_module: None, module_count: None }));
            let listed = OptionFuture::from(asked).await.transpose()?.map_or_else(|| debuggee.modules.clone(), |answer| answer.modules);
            let rows = listed.into_iter().filter(|module| name.as_ref().is_none_or(|name| module.name.contains(name))).map(|module| {
                let files = [module.symbol_file_path.map(|path| format!("symbols {path}")), module.path.map(|path| format!("path {path}")), module.version];
                let flags = [(module.is_optimized, "optimized"), (module.is_user_code, "user code")].into_iter().filter_map(|(on, flag)| (on == Some(true)).then_some(flag));
                Row { value: module.symbol_status, ..Row::new(["module", module.name.as_str()]).facts(files.into_iter().flatten()).facts(flags) }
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
            let thrown = selection.stops.iter().filter(|stop| stop.event.reason == StoppedEventReason::Exception).find_map(|stop| stop.event.thread_id.filter(|&id| stop.holds(id)));
            let thread_id = thread.or(thrown).ok_or(DerangError::Unthrown)?;
            let answer = debuggee.connection.request::<ExceptionInfo>(ExceptionInfoArguments { thread_id }).await?;
            (exception_rows(&answer, &evaluation(None, Some(thread_id), Context::Watch)), Row::new(["exception"]))
        }
    };
    Ok(if rows.is_empty() { vec![tail.value("none")] } else { rows })
}

pub(crate) async fn evaluate(session: &Core, Evaluate { expression, frame, thread, program, form, .. }: Evaluate) -> Result<Vec<Row>, DerangError> {
    let selection = current(session, program, Demand::Live)?;
    let thread = thread.or(selection.thread);
    let framed = (thread.is_some() || frame.is_some()).then(|| selection.frame_id(thread, frame.unwrap_or_default()));
    let frame_id = OptionFuture::from(framed).await.transpose()?;
    let debuggee = &selection.debuggee;
    let asked = async |text: String, context: EvaluateArgumentsContext| {
        let arguments = EvaluateArguments { expression: text, frame_id, line: None, column: None, source: None, context: Some(context), format: None };
        let answer = debuggee.connection.request::<requests::Evaluate>(arguments).await?;
        Ok::<_, DerangError>((answer.result, answer.type_, Container { reference: answer.variables_reference, indexed: answer.indexed_variables, named: answer.named_variables }))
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
                Err(DerangError::Fault(Fault::Refused { .. })) => Ok(()),
                fenced => fenced,
            }?;
            answer
        }
        Form::Set { value, reference: None } if debuggee.capabilities.supports_set_expression == Some(true) => {
            let set = debuggee.connection.request::<requests::SetExpression>(SetExpressionArguments { expression, value, frame_id, format: None }).await?;
            (set.value, set.type_, Container { reference: set.variables_reference.unwrap_or_default(), indexed: set.indexed_variables, named: set.named_variables })
        }
        Form::Set { value, reference } => {
            let searched = reference.is_none().then_some(frame_id.ok_or(DerangError::Thread)).transpose()?;
            let scopes = OptionFuture::from(searched.map(|searched_frame| debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id: searched_frame }))).await.transpose()?;
            let readable = scopes.into_iter().flat_map(|answer| answer.scopes).filter(|scope| scope.variables_reference > 0);
            let listed = stream::iter(readable).then(|scope| variables(debuggee, Container::from(&scope), 0, None).map_ok(move |(listed, ..)| (scope.variables_reference, listed)));
            let declaring = listed.try_filter_map(|(holder, listed)| ready(Ok(listed.iter().any(|held| held.name == expression).then_some(holder))));
            let found = pin!(declaring).try_next().await?;
            let undeclared = || Fault::Undeclared { wanted: Box::new(Capabilities { supports_set_expression: Some(true), ..Capabilities::default() }) };
            let holder = reference.or(found).ok_or_else(undeclared)?;
            let set = debuggee.connection.request::<requests::SetVariable>(SetVariableArguments { variables_reference: holder, name: expression, value, format: None }).await?;
            (set.value, set.type_, Container { reference: set.variables_reference.unwrap_or_default(), indexed: set.indexed_variables, named: set.named_variables })
        }
    };
    keep_containers(session, selection.index, [container]);
    let result = Row::new(["result"]).value(if value.is_empty() { "none" } else { value.as_str() }).facts(facts(kind.as_deref(), container.reference));
    Ok(iter::once(result).chain(stops::take_output(session, "output")).collect())
}

// --- [PROGRAMS]

pub(super) fn current(session: &Core, target: Option<usize>, demand: Demand) -> Result<Selection, DerangError> {
    session.read(|held| {
        let ended = match &held.phase {
            Phase::Failed(cause) => Some(DerangError::Failed { source: cause.clone() }),
            Phase::Exited { code } => Some(DerangError::Exited { code: *code }),
            Phase::Detached => Some(DerangError::Detached),
            Phase::Starting | Phase::Running | Phase::Stopped(_) => None,
        };
        match (ended, demand) {
            (Some(ended), Demand::Live) => Err(ended),
            (Some(_) | None, Demand::Recorded) | (None, Demand::Live) => Ok(()),
        }?;
        let first = session.first_program();
        let lead = || held.phase.focus(None).map(|stop| stop.program);
        let available = || held.debuggees.iter().rposition(|debuggee| !debuggee.connection.is_closed()).map(|index| index.max(first));
        let index = target.or_else(lead).or_else(available).unwrap_or(first);
        let debuggee = held.debuggees.get(index).filter(|_| index >= first).cloned().ok_or(Fault::Program { index })?;
        let stop = held.phase.focus(Some(index));
        let thread = stop.and_then(|stop| stop.thread(&debuggee.threads));
        let frames = held.seen.previous.as_ref().zip(stop).and_then(|(visited, stop)| visited.frames_at(stop, thread)).unwrap_or_default();
        let stops = held.phase.try_as_stopped_ref().into_iter().flat_map(NEVec::iter).filter(|other| other.program == index).cloned().collect();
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
            let elements = NonZero::new(end.saturating_sub(start)).map(|page| listed(Some(VariablesArgumentsFilter::Indexed), Some(start), Some(page.get())));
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
    let name = if value.name.is_empty() { Either::Left(format!("<{position}>")) } else { Either::Right(value.name.as_str()) };
    let length = value.value.chars().count();
    let cut = (length > WIDTH).then(|| format!("cut at {WIDTH} of {length} characters"));
    let call = cut.as_ref().and(whole).zip(value.evaluate_name.as_deref()).map(|(whole, expression)| whole.call(expression));
    let shown = value.value.chars().take(WIDTH).format("");
    Row { call, ..Row::new([Either::Right(label), name]).value(shown).facts(facts(value.type_.as_deref(), value.variables_reference).chain(cut)) }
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
