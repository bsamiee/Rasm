use core::future::ready;
use core::iter;
use core::num::NonZero;
use core::pin::pin;
use core::sync::atomic::{AtomicU64, Ordering};
use std::collections::BTreeMap;
use std::sync::Arc;

use dap_types::{
    Capabilities, EvaluateArguments, EvaluateArgumentsContext, ExceptionDetails, ExceptionInfoArguments, LoadedSourcesArguments, ModulesArguments, Scope, ScopePresentationHint, ScopesArguments,
    SetExpressionArguments, SetVariableArguments, Source, SourceArguments, StoppedEventReason, ThreadsArgument, Variable, VariablesArguments, VariablesArgumentsFilter, requests,
};
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use rasm_mcp::report::{Call, Row};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_with::skip_serializing_none;

use super::{Core, Debuggee, Phase, SessionId, Stop, stops, wire_name};
use crate::adapter::attach::Liveness;
use crate::errors::{DerangError, Fault};
use crate::tools::Derang;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Context {
    #[default]
    Watch,
    #[schemars(description = "Run a debugger console command: an lldb command for C, C++, Rust, and Swift (process handle, memory read, image lookup), a console line for the other adapters")]
    Repl,
    #[schemars(description = "Evaluate an expression to its whole value, which watch answers as the adapter's shortened preview")]
    Clipboard,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Thread {
    #[schemars(description = "Every thread of the program")]
    All,
    #[serde(untagged)]
    Id(i64),
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema, strum::IntoStaticStr)]
#[serde(tag = "of", rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub(crate) enum Subject {
    Frames {
        thread: Option<Thread>,
        start: Option<u64>,
        count: Option<u64>,
    },
    #[schemars(description = "Every scope of frame with its values, or the one scope names")]
    Scopes {
        thread: Option<i64>,
        #[serde(default)]
        #[schemars(description = "Frame index, 0 the top")]
        frame: usize,
        scope: Option<String>,
    },
    Value {
        #[schemars(description = "Ref from the current stop or a read of that stop")]
        reference: u64,
        #[schemars(description = "Zero-based child offset, counting elements alone in arrays an adapter pages")]
        start: Option<u64>,
        #[schemars(description = "Maximum children to return, 0 reading to the end; absent reads one page of arrays an adapter pages and every child elsewhere")]
        count: Option<u64>,
        #[schemars(description = "Levels of children read below the value, 1 when absent")]
        depth: Option<NonZero<u8>>,
    },
    Threads,
    Modules {
        #[schemars(description = "Text a module name holds")]
        name: Option<String>,
    },
    Sources,
    Source {
        #[schemars(description = "Source ref a frame or sources row names")]
        reference: u64,
    },
    Exception {
        thread: Option<i64>,
    },
    #[schemars(description = "Program output and adapter lines")]
    Output {
        #[serde(default)]
        #[schemars(description = "Line to read from, the next value of the last read")]
        since: u64,
    },
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Read {
    pub(crate) session: SessionId,
    #[serde(flatten)]
    pub(crate) of: Subject,
    pub(crate) program: Option<usize> = None,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum Form {
    Set {
        #[schemars(description = "Set expression to this value")]
        value: String,
        #[schemars(description = "Ref of the structured value whose child expression names; the frame's scopes when absent")]
        reference: Option<u64>,
    },
    Evaluated {
        #[serde(default)]
        context: Context,
    },
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[schemars(rename = "Evaluate")]
pub(crate) struct Evaluate<E = String> {
    pub(crate) session: SessionId,
    #[schemars(description = "Expression, console command, or with value the variable name or expression to set")]
    pub(crate) expression: E,
    #[schemars(description = "Frame index, 0 the top")]
    pub(crate) frame: Option<usize>,
    pub(crate) thread: Option<i64>,
    pub(crate) program: Option<usize>,
    #[serde(flatten)]
    pub(crate) form: Form,
}

impl Evaluate {
    fn call(&self, expression: &str) -> Call { Call::new(Derang::evaluate_tool_attr, &Evaluate { expression, ..self.clone() }) }
}

#[derive(Debug, Clone, Copy)]
pub(super) enum Demand {
    Live,
    Recorded,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Selection {
    pub(super) debuggee: Arc<Debuggee>,
    pub(super) index: usize,
    pub(super) thread: Option<i64>,
    pub(super) observed: u64,
    previous: Option<Arc<stops::PreviousStop>>,
    phase: Phase,
}

impl Selection {
    fn stops(&self) -> impl Iterator<Item = &Stop> { self.phase.stops().filter(|stop| stop.program == self.index) }

    pub(super) fn holds(&self, thread: i64) -> bool { self.stops().any(|stop| stop.holds(thread)) }

    pub(super) async fn frame_id(&self, session: &Core, thread: Option<i64>, frame: usize) -> Result<u64, DerangError> {
        session.read(|held| held.matches_revision(self.index, self.debuggee.revision).ok_or(DerangError::StaleStop { program: self.index }))?;
        let id = match self.previous.as_ref().filter(|_| thread == self.thread).and_then(|stop| stop.stack.get(frame)) {
            Some(held) => held.id,
            None => self.debuggee.frame(thread, frame).await?.id,
        };
        session.read(|held| held.matches_revision(self.index, self.debuggee.revision).ok_or(DerangError::StaleStop { program: self.index }))?;
        Ok(id)
    }

    pub(super) fn container(&self, session: &Core, reference: u64) -> Result<Container, DerangError> {
        session.read(|held| {
            held.matches_revision(self.index, self.debuggee.revision).ok_or(DerangError::StaleStop { program: self.index })?;
            held.containers.get(&self.index).and_then(|refs| refs.containers.get(&reference)).copied().ok_or(DerangError::Reference { program: self.index, reference })
        })
    }
}

#[derive(Debug, Clone, Copy)]
pub(super) struct Container {
    pub(super) reference: u64,
    indexed: Option<u64> = None,
    named: Option<u64> = None,
}

#[derive(Debug, Default)]
pub(super) struct References {
    containers: BTreeMap<u64, Container>,
    handles: BTreeMap<u64, u64>,
}

impl References {
    fn register(&mut self, ids: &AtomicU64, container: Container) -> u64 {
        match container.reference {
            0 => 0,
            native => {
                let handle = *self.handles.entry(native).or_insert_with(|| ids.fetch_add(1, Ordering::Relaxed));
                self.containers.insert(handle, container);
                handle
            }
        }
    }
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
        let handles = keep_containers(session, selection.index, selection.debuggee.revision, iter::chain([container], listed.iter().map(Container::from)))?;
        let mut handles = handles.into_iter();
        let reference = handles.next().ok_or(DerangError::StaleStop { program: selection.index })?;
        let deeper = depth.and_then(|depth| NonZero::new(depth.get().saturating_sub(1)));
        let rows = stream::iter(iter::zip(listed, handles).enumerate()).then(async |(position, (value, handle))| {
            let child = deeper.filter(|_| value.variables_reference > 0).map(|deeper| Box::pin(values(session, selection, Container::from(&value), 0, None, Some(deeper), whole)));
            let rows = OptionFuture::from(child).await.transpose()?;
            Ok::<_, DerangError>(variable("value", position, &value, handle, whole).rows(rows.into_iter().flatten()))
        });
        let mut rows = rows.try_collect::<Vec<_>>().await?;
        let more = NonZero::new(total.saturating_sub(end)).map(|more| {
            let of = Subject::Value { reference, start: Some(end), count, depth };
            Row::new(["value"]).value(format_args!("{more} more")).call(Call::new(Derang::read_tool_attr, &Read { session: session.id, of, program: Some(selection.index) }))
        });
        rows.extend(more);
        Ok(rows)
    }
    let demand = match of {
        Subject::Modules { .. } | Subject::Output { .. } => Demand::Recorded,
        Subject::Frames { .. } | Subject::Scopes { .. } | Subject::Value { .. } | Subject::Threads | Subject::Sources | Subject::Source { .. } | Subject::Exception { .. } => Demand::Live,
    };
    let selection = current(session, target, demand)?;
    let debuggee = &selection.debuggee;
    let next = |subject: Subject| Call::new(Derang::read_tool_attr, &Read { session: session.id, of: subject, program: Some(selection.index) });
    let evaluation = |frame, thread, context| Evaluate { session: session.id, expression: String::new(), frame, thread, program: Some(selection.index), form: Form::Evaluated { context } };
    let label: &'static str = (&of).into();
    let rows: Vec<Row> = match of {
        Subject::Output { since } => vec![super::output::read(session, since, target)],
        Subject::Frames { thread, start, count } => {
            let threads = match (thread, selection.thread) {
                (Some(Thread::Id(asked)), _) | (None, Some(asked)) => Some(vec![asked]),
                (Some(Thread::All), _) if selection.stops().next().is_some() => {
                    let listed = debuggee.connection.request::<requests::Threads>(ThreadsArgument {}).await?.threads;
                    Some(listed.into_iter().map(|listed| listed.id).filter(|&id| selection.holds(id)).collect())
                }
                (Some(Thread::All), _) | (None, None) => None,
            };
            let start = start.unwrap_or_default();
            let stacks = stream::iter(threads.iter().flatten().copied()).then(async |id| debuggee.frames(Some(id), start, count).await.map(|(frames, total)| (id, frames, total)));
            let traces = stacks.and_then(async |(id, frames, total)| {
                let frames = stops::resolve_frames(session, &frames).await?;
                let end = start.saturating_add(frames.len().saturating_cast());
                let rows = iter::zip(start.., &frames).map(|(position, held)| stops::frame_row(position, held, &debuggee.modules));
                let rows = rows.chain(stops::more_frames(session, end, total.unwrap_or(end), Some(id), Some(selection.index)));
                Ok(match thread {
                    Some(Thread::All) => vec![Row::new([format_args!("thread {id}")]).rows(rows)],
                    Some(Thread::Id(_)) | None => rows.collect(),
                })
            });
            match &threads {
                None => vec![session.read(|state| stops::phase_row(session, state))],
                Some(_) => traces.try_collect::<Vec<_>>().await?.into_iter().flatten().collect(),
            }
        }
        Subject::Scopes { thread, frame, scope } => {
            let thread = thread.or(selection.thread);
            let scopes = debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id: selection.frame_id(session, thread, frame).await? }).await?.scopes;
            let handles = keep_containers(session, selection.index, debuggee.revision, scopes.iter().map(Container::from))?;
            let selected = locals(&scopes);
            let whole = (debuggee.capabilities.supports_clipboard_context == Some(true)).then(|| evaluation(Some(frame), thread, Context::Clipboard));
            let named = iter::zip(&scopes, handles).enumerate().filter(|(_, (held, _))| scope.as_ref().is_none_or(|name| &held.name == name));
            let rows = stream::iter(named)
                .then(async |(index, (held, handle))| {
                    let expanded = held.variables_reference > 0 && (scope.is_some() || selected(index, held));
                    let nested = OptionFuture::from(expanded.then(|| values(session, &selection, Container::from(held), 0, None, None, whole.as_ref()))).await.transpose()?;
                    let row = Row::new(["scope", held.name.as_str()]).facts(facts(None, handle));
                    Ok::<_, DerangError>(match (held.variables_reference, nested) {
                        (0, _) => row,
                        (_, Some(values)) => row.rows(values),
                        (_, None) => row.call(next(Subject::Scopes { thread, frame, scope: Some(held.name.clone()) })),
                    })
                })
                .try_collect::<Vec<_>>()
                .await?;
            scope.filter(|_| rows.is_empty()).map_or(Ok(rows), |given| Err(Fault::Absent { given, held: scopes.into_iter().map(|held| held.name).collect() }))?
        }
        Subject::Value { reference, start, count, depth } => {
            let container = selection.container(session, reference)?;
            let rows = values(session, &selection, container, start.unwrap_or_default(), count, depth, None).await?;
            rows.into_iter().pad_using(1, |_| Row::new([label]).value("none").call(next(Subject::Scopes { thread: None, frame: 0, scope: None }))).collect()
        }
        Subject::Threads => {
            let first = session.first_program();
            let included = |index| target.is_none_or(|asked| index == asked);
            let chosen = session.read(|state| state.debuggees.iter().enumerate().skip(first).filter(|&(index, _)| included(index)).map(|(index, held)| (index, held.clone())).collect_vec());
            let stopped = selection.phase.stops().filter(|stop| included(stop.program)).into_group_map_by(|stop| stop.program);
            let row = |program, id, name| {
                let mut holds = stopped.get(&program).into_iter().flatten().filter(|stop| stop.holds(id)).peekable();
                let status = holds.peek().map(|_| "stopped");
                let reason = holds.find(|stop| stop.event.thread_id == Some(id)).map(|stop| wire_name(&stop.event.reason));
                Row { value: name, ..Row::new([format_args!("thread {id}")]).facts(status).facts(reason) }
            };
            let threads = async |(program, held): (usize, Arc<Debuggee>)| {
                let head = Row::new([format_args!("program {program}")]);
                let live = if stopped.contains_key(&program) { Liveness::Stopped } else { Liveness::Running };
                let listed = |thread: dap_types::Thread| row(program, thread.id, Some(thread.name));
                let known = |&id| row(program, id, None);
                let answer = OptionFuture::from((!held.ended).then(|| held.connection.request::<requests::Threads>(ThreadsArgument {}))).await.transpose();
                match answer {
                    Err(DerangError::Fault(Fault::Refused { .. })) => Ok(head.value(live).rows(held.threads.iter().map(known))),
                    Ok(None) | Err(DerangError::Died { .. }) => Ok(head.value("gone")),
                    Ok(Some(answer)) => Ok(head.value(live).rows(answer.threads.into_iter().map(listed))),
                    Err(error) => Err(error),
                }
            };
            stream::iter(chosen).then(threads).try_collect().await?
        }
        Subject::Modules { name } => {
            let served = debuggee.capabilities.supports_modules_request == Some(true) && !debuggee.ended && !debuggee.connection.is_closed();
            let asked = served.then(|| debuggee.connection.request::<requests::Modules>(ModulesArguments { start_module: None, module_count: None }));
            let answer = OptionFuture::from(asked).await.transpose()?;
            let listed = answer.as_ref().map_or(&debuggee.modules, |reply| &reply.modules);
            let rows = listed.iter().filter(|module| name.as_ref().is_none_or(|name| module.name.contains(name))).map(|module| {
                let files = [module.symbol_file_path.as_ref().map(|path| format!("symbols {path}")), module.path.as_ref().map(|path| format!("path {path}"))];
                let flags = [(module.is_optimized, "optimized"), (module.is_user_code, "user code")].into_iter().filter_map(|(on, flag)| (on == Some(true)).then_some(flag));
                Row { value: module.symbol_status.clone(), ..Row::new(["module", module.name.as_str()]).facts(files.into_iter().flatten()).facts(&module.version).facts(flags) }
            });
            rows.collect()
        }
        Subject::Sources => {
            require!(debuggee, supports_loaded_sources_request)?;
            let sources = debuggee.connection.request::<requests::LoadedSources>(LoadedSourcesArguments {}).await?.sources;
            let rows = sources.into_iter().map(|source| Row { value: source.path.or(source.name), ..Row::new(["source"]).facts(facts(None, source.source_reference.unwrap_or_default())) });
            rows.collect()
        }
        Subject::Source { reference } => {
            let source = Source { name: None, path: None, source_reference: Some(reference), presentation_hint: None, origin: None, sources: None, adapter_data: None, checksums: None };
            let answer = debuggee.connection.request::<requests::Source>(SourceArguments { source: Some(source), source_reference: reference }).await?;
            let rows = iter::zip(1_u64.., answer.content.lines()).map(|(number, line)| Row::new([number]).value(line));
            rows.collect()
        }
        Subject::Exception { thread } => {
            require!(debuggee, supports_exception_info_request)?;
            let thrown = selection.stops().filter(|stop| stop.event.reason == StoppedEventReason::Exception).find_map(|stop| stop.event.thread_id.filter(|&id| stop.holds(id)));
            let thread_id = thread.or(thrown).ok_or(DerangError::Unthrown)?;
            let answer = debuggee.connection.request::<ExceptionInfo>(ExceptionInfoArguments { thread_id }).await?;
            exception_rows(&answer, &evaluation(None, Some(thread_id), Context::Watch), true)
        }
    };
    Ok(rows.into_iter().pad_using(1, |_| Row::new([label]).value("none")).collect())
}

pub(crate) async fn evaluate(session: &Core, Evaluate { expression, frame, thread, program, form, .. }: Evaluate) -> Result<Vec<Row>, DerangError> {
    let selection = current(session, program, Demand::Live)?;
    let thread = thread.or(selection.thread);
    let framed = (thread.is_some() || frame.is_some()).then(|| selection.frame_id(session, thread, frame.unwrap_or_default()));
    let frame_id = OptionFuture::from(framed).await.transpose()?;
    let debuggee = &selection.debuggee;
    let asked = async |text: String, context: EvaluateArgumentsContext| {
        let arguments = EvaluateArguments { expression: text, frame_id, line: None, column: None, source: None, context: Some(context), format: None };
        let answer = debuggee.connection.request::<requests::Evaluate>(arguments).await?;
        Ok::<_, DerangError>((answer.result, answer.type_, Container { reference: answer.variables_reference, indexed: answer.indexed_variables, named: answer.named_variables }))
    };
    let mutation = matches!(form, Form::Set { .. });
    let (value, kind, container) = match form {
        Form::Evaluated { context: Context::Watch } => asked(expression, EvaluateArgumentsContext::Watch).await?,
        Form::Evaluated { context: Context::Clipboard } => {
            require!(debuggee, supports_clipboard_context)?;
            asked(expression, EvaluateArgumentsContext::Clipboard).await?
        }
        Form::Evaluated { context: Context::Repl } => {
            OptionFuture::from(frame_id.map(|frame_id| debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id }))).await.transpose()?;
            let answer = asked(format!("{}{expression}", session.start.language.profile().console), EvaluateArgumentsContext::Repl).await?;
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
            require!(debuggee, supports_set_variable)?;
            let searched = reference.is_none().then_some(frame_id.ok_or(DerangError::Thread)).transpose()?;
            let scopes = OptionFuture::from(searched.map(|searched_frame| debuggee.connection.request::<requests::Scopes>(ScopesArguments { frame_id: searched_frame }))).await.transpose()?;
            let readable = scopes.into_iter().flat_map(|answer| answer.scopes).filter(|scope| scope.variables_reference > 0);
            let listed = stream::iter(readable).then(|scope| variables(debuggee, Container::from(&scope), 0, None).map_ok(move |(listed, ..)| (scope.variables_reference, listed)));
            let declaring = listed.try_filter_map(|(holder, listed)| ready(Ok(listed.iter().any(|held| held.name == expression).then_some(holder))));
            let found = pin!(declaring).try_next().await?;
            let undeclared = || Fault::Undeclared { wanted: Box::new(Capabilities { supports_set_expression: Some(true), ..Capabilities::default() }) };
            let holder = reference.map(|handle| selection.container(session, handle).map(|container| container.reference)).transpose()?.or(found).ok_or_else(undeclared)?;
            let set = debuggee.connection.request::<requests::SetVariable>(SetVariableArguments { variables_reference: holder, name: expression, value, format: None }).await?;
            (set.value, set.type_, Container { reference: set.variables_reference.unwrap_or_default(), indexed: set.indexed_variables, named: set.named_variables })
        }
    };
    let handle = session.state.send_modify(|held| {
        let current = held.matches_revision(selection.index, debuggee.revision);
        (current && mutation).then(|| held.invalidate(selection.index));
        match (current, container.reference) {
            (true, 1..) => held.containers.entry(selection.index).or_default().register(&session.reference_ids, container),
            (false, _) | (_, 0) => 0,
        }
    });
    let result = Row::new(["result"]).value(if value.is_empty() { "none" } else { value.as_str() }).facts(facts(kind.as_deref(), handle));
    Ok(iter::once(result).chain(super::output::take_output(session, "output")).collect())
}

// --- [PROGRAMS]

pub(super) fn current(session: &Core, target: Option<usize>, demand: Demand) -> Result<Selection, DerangError> {
    session.read(|held| {
        match (&held.phase, demand) {
            (Phase::Failed(cause), Demand::Live) => Err(DerangError::Failed { source: cause.clone() }),
            (Phase::Exited, Demand::Live) => Err(DerangError::Exited { code: held.exit }),
            (Phase::Detached, Demand::Live) => Err(DerangError::Detached),
            (Phase::Starting | Phase::Running | Phase::Stopped(_), Demand::Live | Demand::Recorded) | (Phase::Exited | Phase::Failed(_) | Phase::Detached, Demand::Recorded) => Ok(()),
        }?;
        let first = session.first_program();
        let lead = || held.phase.focus(None).map(|stop| stop.program);
        let available = || held.debuggees.iter().rposition(|debuggee| !debuggee.ended && !debuggee.connection.is_closed()).map(|index| index.max(first));
        let index = target.or_else(lead).or_else(available).unwrap_or(first);
        let debuggee = held.debuggees.get(index).filter(|_| index >= first).cloned().ok_or(Fault::Program { index })?;
        let stop = held.phase.focus(Some(index));
        let thread = stop.and_then(|stop| stop.thread(&debuggee.threads));
        let previous =
            held.seen.previous.as_ref().filter(|visited| visited.thread == thread && visited.revision == debuggee.revision && stop.is_some_and(|stop| stop.sequence == visited.sequence)).cloned();
        Ok(Selection { debuggee, index, thread, observed: held.stops, previous, phase: held.phase.clone() })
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
            let named = (container.named != Some(0) && start == 0).then(|| listed(Some(VariablesArgumentsFilter::Named), None, None));
            let elements = NonZero::new(end.saturating_sub(start)).map(|page| listed(Some(VariablesArgumentsFilter::Indexed), Some(start), Some(page.get())));
            let mut named = OptionFuture::from(named).await.transpose()?.unwrap_or_default();
            named.extend(OptionFuture::from(elements).await.transpose()?.into_iter().flatten());
            Ok((named, end, indexed))
        }
    }
}

pub(super) fn keep_containers(session: &Core, program: usize, revision: u64, shown: impl IntoIterator<Item = Container>) -> Result<Vec<u64>, DerangError> {
    session.state.send_modify(|held| {
        held.matches_revision(program, revision).ok_or(DerangError::StaleStop { program })?;
        let refs = held.containers.entry(program).or_default();
        Ok(shown.into_iter().map(|container| refs.register(&session.reference_ids, container)).collect())
    })
}

pub(super) fn locals(scopes: &[Scope]) -> impl Fn(usize, &Scope) -> bool + use<> {
    let local = |scope: &Scope| scope.variables_reference > 0 && matches!(scope.presentation_hint, Some(ScopePresentationHint::Locals | ScopePresentationHint::Arguments));
    let fallback = scopes.iter().position(|scope| scope.variables_reference > 0 && scope.presentation_hint.is_none()).filter(|_| !scopes.iter().any(local));
    move |index, scope| local(scope) || fallback == Some(index)
}

// --- [ROWS]

pub(super) fn variable(label: &str, position: usize, value: &Variable, reference: u64, whole: Option<&Evaluate>) -> Row {
    const WIDTH: usize = 400;
    let name = if value.name.is_empty() { Either::Left(format!("<{position}>")) } else { Either::Right(value.name.as_str()) };
    let length = value.value.chars().count();
    let cut = (length > WIDTH).then(|| format!("cut at {WIDTH} of {length} characters"));
    let call = cut.as_ref().and(whole).zip(value.evaluate_name.as_deref()).map(|(whole, expression)| whole.call(expression));
    let shown = value.value.chars().take(WIDTH).format("");
    Row { call, ..Row::new([Either::Right(label), name]).value(shown).facts(facts(value.type_.as_deref(), reference).chain(cut)) }
}

pub(super) fn exception_rows(thrown: &ExceptionInfo, watched: &Evaluate, traced: bool) -> Vec<Row> {
    let trace = |held: &ExceptionDetails| {
        let lines = held.stack_trace.iter().filter(|_| traced).flat_map(|trace| trace.lines()).filter(|line| !line.trim().is_empty());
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
