use core::iter;
use std::collections::BTreeMap;
use std::error::Report;

use dap_types::{Module, StoppedEventReason, Thread, Variable};
use itertools::{EitherOrBoth, Itertools as _};
use rasm_mcp::Row;

use crate::DerangError;
use crate::breakpoints::{Binding, Placed, Registry};
use crate::session::{Debuggee, Frame, Phase, Printed, Scoped, Stop, Stopped, Thrown, Valued, spelled};
use crate::tools::{Action, Derang, Of, Read, Resume, followed};

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHOWN_FRAMES: usize = 5;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Default)]
pub(crate) struct Seen {
    stop: u64,
    output: u64,
    ended: bool,
    previous: Option<(Frame, Vec<Variable>)>,
}

impl Seen {
    pub(crate) const fn output(&self) -> u64 { self.output }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn phase(key: u32, phase: &Phase) -> Row {
    let state = Row::new(["state"]);
    let waited = || followed(Derang::resume_tool_attr, &Resume { action: Action::Wait, session: Some(key), thread: None, target: None, wait_seconds: None });
    match phase {
        Phase::Starting => Row { call: waited(), ..state.value("starting") },
        Phase::Running => Row { call: waited(), ..state.value("running") },
        Phase::Stopped(Stop { event, program, sequence: _ }) => {
            let reason = (event.reason != StoppedEventReason::Unknown).then(|| spelled(&event.reason)).flatten();
            let facts = iter::chain(reason, event.description.clone()).chain(event.text.clone()).chain(event.thread_id.map(|thread| format!("thread {thread}")));
            state.value("stopped").facts(facts.chain((*program > 0).then(|| format!("program {program}"))).unique())
        }
        Phase::Exited { code } => state.value("exited").facts(code.map(|code| format!("code {code}"))),
        Phase::Failed(cause) => state.value("failed").facts([Report::new(cause)]),
        Phase::Detached => state.value("detached"),
    }
}

pub(crate) fn snapshot(key: u32, held: &Debuggee, stopped: Option<Result<Stopped, DerangError>>, printed: Printed, seen: &Seen) -> (Vec<Row>, Seen) {
    const SHOWN_LOCALS: usize = 60;
    let changed = |pair: EitherOrBoth<(String, String), (String, String)>| match pair {
        EitherOrBoth::Both((_, was), (_, now)) if was == now => None,
        EitherOrBoth::Both((name, was), (_, now)) => Some(Row::new(["changed".to_owned(), name]).value(format!("{was} -> {now}"))),
        EitherOrBoth::Left((name, was)) => Some(Row::new(["changed".to_owned(), name]).value(format!("{was} -> (gone)"))),
        EitherOrBoth::Right((name, now)) => Some(Row::new(["changed".to_owned(), name]).value(format!("(none) -> {now}"))),
    };
    let pairs = |values: &[Variable]| values.iter().map(|value| (value.name.clone(), value.value.clone())).collect::<BTreeMap<_, _>>();
    let stop = |Stopped { frames: listed, total, focus, locals, exception, loaded }: Stopped| {
        let repeated = seen.previous.as_ref().filter(|(was, _)| focus.as_ref().is_some_and(|now| (&now.name, &now.path) == (&was.name, &was.path)));
        let differences = repeated.map(|(_, before)| pairs(before).into_iter().merge_join_by(pairs(&locals), |(was, _), (now, _)| was.cmp(now)).filter_map(changed).collect_vec());
        let none = differences.as_ref().filter(|rows| rows.is_empty()).map(|_| Row::new(["changed"]).value("none"));
        let values = differences.unwrap_or_else(|| locals.iter().take(SHOWN_LOCALS).map(|value| variable("local", value).cut(2)).collect());
        let scopes = || followed(Derang::read_tool_attr, &Read { session: Some(key), of: Of::Scopes { thread: None, frame: 0, scope: None }, target: None });
        let more = locals.len().checked_sub(SHOWN_LOCALS).filter(|more| *more > 0).map(|more| Row { call: scopes(), ..Row::new(["locals"]).value(format!("{more} more")) });
        let rows = exception.iter().flat_map(thrown).chain(frames(key, &listed, total, 0, SHOWN_FRAMES)).chain(loaded.as_ref().map(module)).chain(values).chain(none).chain(more).collect_vec();
        (rows, focus.map(|focus| (focus, locals)))
    };
    let (stop, previous) = match stopped {
        Some(Ok(stopped)) => stop(stopped),
        Some(Err(error)) => (vec![Row::new(["stop"]).value("unread").facts([Report::new(error)])], seen.previous.clone()),
        None => (Vec::new(), seen.previous.clone()),
    };
    let exited = held.registry.placed.iter().filter(|placed| matches!(held.phase, Phase::Exited { code: _ }) && placed.line().is_some() && placed.log.is_none() && placed.stops == 0);
    let unhit = exited.map(|placed| {
        let label = match placed.binding {
            Binding::Bound { moved: _ } => "unhit",
            Binding::Pending | Binding::Failed => "unbound",
        };
        breakpoint(placed, label)
    });
    let children = held.programs.iter().enumerate().skip(1).map(|(index, program)| Row::new(["child".to_owned(), index.to_string()]).value(&program.name));
    let (output, next) = output(key, seen.output, printed, Row::new(["output"]));
    let rows = iter::once(phase(key, &held.phase)).chain(stop).chain(unhit).chain(children).chain(output).collect();
    (rows, Seen { stop: held.stops, output: next, ended: held.phase.ended(), previous })
}

pub(crate) fn noticed(key: u32, held: &Debuggee, printed: Printed, seen: &Seen) -> (Vec<Row>, Seen) {
    let labels = vec!["session".to_owned(), key.to_string()];
    let fresh = held.phase.stopped().map_or_else(|| held.phase.ended() && !seen.ended, |stop| stop.sequence > seen.stop);
    let read = || followed(Derang::read_tool_attr, &Read { session: Some(key), of: Of::Frames { thread: None, start: None }, target: None });
    let changed = fresh.then(|| Row { head: labels.clone(), call: held.phase.stopped().and_then(|_| read()), ..phase(key, &held.phase) });
    let (output, next) = output(key, seen.output, printed, Row { head: labels, ..Row::default() });
    (changed.into_iter().chain(output).collect(), Seen { stop: held.stops, output: next, ended: held.phase.ended(), ..seen.clone() })
}

pub(crate) fn frames(key: u32, frames: &[Frame], total: Option<u64>, start: u64, shown: usize) -> Vec<Row> {
    let row = |position: usize, frame: &Frame| {
        let at = frame.path.as_ref().map(|path| format!("{path}:{}", frame.line));
        Row { cut: (position >= SHOWN_FRAMES).then_some(1), ..Row::new(["frame".to_owned(), frame.index.to_string()]).value(&frame.name).facts(at) }
    };
    let runs = frames.iter().take(shown).enumerate().chunk_by(|(_, frame)| frame.external);
    let rows = runs.into_iter().flat_map(|(hidden, run)| match (hidden, run.collect_vec().as_slice()) {
        (true, [(_, first), .., (_, last)]) => vec![Row::new(["frames".to_owned(), format!("{}-{}", first.index, last.index)]).value("external, no source")],
        (true, listed @ ([] | [_])) | (false, listed) => listed.iter().map(|(position, frame)| row(*position, frame)).collect(),
    });
    let end = start.saturating_add(frames.len().min(shown).saturating_cast());
    let more = total.unwrap_or_else(|| start.saturating_add(frames.len().saturating_cast())).checked_sub(end).filter(|more| *more > 0);
    let listed = |count: u64| {
        let later = followed(Derang::read_tool_attr, &Read { session: Some(key), of: Of::Frames { thread: None, start: Some(end) }, target: None });
        Row { call: later, ..Row::new(["frames"]).value(format!("{count} more")) }
    };
    rows.chain(more.map(listed)).collect()
}

pub(crate) fn variable(label: &str, value: &Variable) -> Row {
    Row::new([label, value.name.as_str()]).value(&value.value).facts(held(value.type_.as_deref(), value.variables_reference, value.memory_reference.as_deref()))
}

pub(crate) fn evaluated(Valued { value, kind, reference, memory }: Valued, printed: Printed) -> Vec<Row> {
    let result = Row::new(["result"]).value(value).facts(held(kind.as_deref(), reference, memory.as_deref()));
    iter::once(result).chain(printed.lines.into_iter().map(|line| Row::new(["printed"]).value(line))).collect()
}

pub(crate) fn scoped(frame: usize, scopes: Vec<Scoped>) -> Vec<Row> {
    let rows = scopes.into_iter().map(|Scoped { scope, values }| {
        let facts = iter::once(format!("ref {}", scope.variables_reference)).chain(values.is_none().then(|| "read by its ref".to_owned()));
        let label = scope.name.to_lowercase();
        Row::new(["scope", scope.name.as_str()]).facts(facts).rows(values.iter().flatten().map(|value| variable(&label, value)))
    });
    iter::once(Row::new(["frame"]).value(frame)).chain(rows).collect()
}

pub(crate) fn module(module: &Module) -> Row {
    let flags = [module.is_optimized.filter(|on| *on).map(|_| "optimized"), module.is_user_code.filter(|on| *on).map(|_| "user code")];
    let facts = iter::chain(&module.symbol_file_path, &module.path).cloned().chain(module.version.clone()).chain(flags.into_iter().flatten().map(str::to_owned));
    Row::new(["module", module.name.as_str()]).value(module.symbol_status.as_deref().unwrap_or("symbols unstated")).facts(facts)
}

pub(crate) fn thrown(thrown: &Thrown) -> Vec<Row> {
    let details = thrown.details.as_ref();
    let head = Row::new(["exception"])
        .value(&thrown.exception_id)
        .facts(iter::chain(&thrown.description, details.and_then(|held| held.message.as_ref())).chain(details.and_then(|held| held.type_name.as_ref())));
    let lines = details.and_then(|held| held.stack_trace.as_deref()).into_iter().flat_map(str::lines).flat_map(|line| line.split("\\n")).map(str::trim);
    let trace = lines.filter(|line| !line.is_empty()).map(|line| Row::new(["trace"]).value(line).cut(1));
    iter::once(head).chain(trace).collect()
}

pub(crate) fn threads(threads: Vec<Thread>, stopped: Option<i64>) -> Vec<Row> {
    threads.into_iter().map(|held| Row::new(["thread".to_owned(), held.id.to_string()]).value(held.name).facts((Some(held.id) == stopped).then_some("stopped"))).collect()
}

pub(crate) fn breakpoints(registry: &Registry, armed: &[String], filters: &[String]) -> Vec<Row> {
    let rows = registry.placed.iter().map(|placed| breakpoint(placed, "breakpoint")).collect_vec();
    let none = rows.is_empty().then(|| Row::new(["breakpoints"]).value("none"));
    let lists = [("exceptions", armed), ("filters", filters)].into_iter().filter(|(_, listed)| !listed.is_empty()).map(|(label, listed)| Row::new([label]).value(listed.join(", ")));
    rows.into_iter().chain(none).chain(lists).collect()
}

pub(crate) fn printed(Printed { lines, next, dropped }: Printed) -> Vec<Row> {
    let dropped = dropped.then(|| Row::new(["dropped"]).value("older lines left the kept window"));
    lines.into_iter().map(|line| Row::new(["output"]).value(line)).chain([Row::new(["next"]).value(next)]).chain(dropped).collect()
}

fn output(key: u32, since: u64, Printed { lines, next, dropped: _ }: Printed, hidden: Row) -> (Vec<Row>, u64) {
    const SHOWN_LINES: usize = 40;
    let runs = lines.into_iter().dedup_with_count().collect_vec();
    let skipped = runs.len().saturating_sub(SHOWN_LINES);
    let earlier = (skipped > 0).then(|| {
        let read = followed(Derang::read_tool_attr, &Read { session: Some(key), of: Of::Output { since }, target: None });
        Row { call: read, ..hidden.value(format!("{skipped} earlier output lines")) }
    });
    let shown = runs.into_iter().skip(skipped).map(|(times, line)| Row::new(["output"]).value(line).facts((times > 1).then(|| format!("{times} times"))).cut(0));
    (earlier.into_iter().chain(shown).collect(), next)
}

fn breakpoint(placed: &Placed, label: &str) -> Row {
    let conditions = [placed.condition.as_ref().map(|held| format!("if {held}")), placed.hit.as_ref().map(|held| format!("hit {held}")), placed.log.as_ref().map(|held| format!("log {held}"))];
    let facts = iter::chain((placed.stops > 0).then(|| format!("stopped {} times", placed.stops)), placed.message.clone()).chain(conditions.into_iter().flatten());
    Row::new([placed.line().map_or("function", |_| label).to_owned(), placed.anchor.to_string()]).value(&placed.binding).facts(facts)
}

fn held(kind: Option<&str>, reference: u64, memory: Option<&str>) -> impl Iterator<Item = String> {
    let kind = kind.filter(|kind| !kind.is_empty()).map(|kind| format!("type {kind}"));
    iter::chain(kind, (reference > 0).then(|| format!("ref {reference}"))).chain(memory.map(|memory| format!("memory {memory}")))
}
