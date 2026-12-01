use std::collections::BTreeMap;

use itertools::Itertools as _;

use crate::adapter::Liveness;
use crate::session::{Evaluated, Frame, Phase, Placed, Printed, Reading, Registry, Released, Snapshot, Variable};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub(crate) fn snapshot(snapshot: &Snapshot) -> String {
    let mut out = String::new();
    match &snapshot.phase {
        Phase::Starting => line(&mut out, "state", "starting"),
        Phase::Running => line(&mut out, "state", "running"),
        Phase::Stopped(stop) => {
            line(&mut out, "state", "stopped");
            line(&mut out, "reason", &stop.reason);
            optional(&mut out, "description", stop.description.as_deref());
            optional(&mut out, "text", stop.text.as_deref());
            optional(&mut out, "thread", stop.thread.map(|thread| thread.to_string()).as_deref());
            if stop.target > 0 {
                line(&mut out, "target", &stop.target.to_string());
            }
        }
        Phase::Exited { code } => {
            line(&mut out, "state", "exited");
            optional(&mut out, "code", code.map(|code| code.to_string()).as_deref());
        }
        Phase::Failed { cause } => {
            line(&mut out, "state", "failed");
            line(&mut out, "cause", cause);
        }
    }
    optional(&mut out, "exception", snapshot.exception.as_deref());
    frames(&mut out, &snapshot.frames);
    snapshot.locals.iter().flatten().for_each(|held| variable(&mut out, "local", held));
    snapshot.changed.iter().flatten().for_each(|(name, change)| {
        let value = format!("{} -> {}", change.before.as_deref().unwrap_or("(none)"), change.after.as_deref().unwrap_or("(gone)"));
        line(&mut out, &format!("changed {name}"), &value);
    });
    if snapshot.changed.as_ref().is_some_and(BTreeMap::is_empty) {
        line(&mut out, "changed", "none");
    }
    snapshot.unbound.iter().for_each(|held| placed(&mut out, "unbound", held));
    snapshot.unhit.iter().for_each(|held| placed(&mut out, "unhit", held));
    snapshot.children.iter().enumerate().for_each(|(index, name)| line(&mut out, &format!("child {}", index.saturating_add(1)), name));
    snapshot.output.iter().for_each(|text| line(&mut out, "output", text));
    out
}

#[must_use]
pub(crate) fn registry(registry: &Registry, filters: &[String]) -> String {
    let mut out = String::new();
    registry.lines.iter().for_each(|held| placed(&mut out, "breakpoint", held));
    registry.functions.iter().for_each(|function| {
        let extra = [function.condition.as_ref().map(|condition| format!("if {condition}")), function.hit.as_ref().map(|hit| format!("hit {hit}"))].into_iter().flatten().join(", ");
        line(&mut out, "function", &[function.name.clone(), extra].into_iter().filter(|part| !part.is_empty()).join(", "));
    });
    if !registry.exceptions.is_empty() {
        line(&mut out, "exceptions", &registry.exceptions.join(", "));
    }
    if !filters.is_empty() {
        line(&mut out, "filters", &filters.join(", "));
    }
    if out.is_empty() {
        line(&mut out, "breakpoints", "none");
    }
    out
}

#[must_use]
pub(crate) fn reading(reading: &Reading) -> String {
    let mut out = String::new();
    match reading {
        Reading::Children { variables } => variables.iter().for_each(|held| variable(&mut out, "value", held)),
        Reading::Frame { frames, chosen, scopes } => {
            self::frames(&mut out, frames);
            line(&mut out, "frame", &chosen.to_string());
            for scope in scopes {
                line(&mut out, "scope", &format!("{} ref {}", scope.name, scope.reference));
                let label = scope.name.to_lowercase();
                for held in scope.variables.iter().flatten() {
                    variable(&mut out, &label, held);
                }
            }
        }
    }
    if out.is_empty() {
        line(&mut out, "values", "none");
    }
    out
}

#[must_use]
pub(crate) fn evaluated(evaluated: &Evaluated) -> String {
    let mut out = String::new();
    line(&mut out, "result", &evaluated.result);
    optional(&mut out, "type", evaluated.kind.as_deref());
    if evaluated.reference > 0 {
        line(&mut out, "ref", &evaluated.reference.to_string());
    }
    evaluated.printed.iter().for_each(|text| line(&mut out, "printed", text));
    out
}

#[must_use]
pub(crate) fn lines(lines: &Printed) -> String {
    let mut out = String::new();
    lines.lines.iter().for_each(|text| line(&mut out, "output", text));
    line(&mut out, "next", &lines.next.to_string());
    if lines.dropped {
        line(&mut out, "dropped", "older lines left the kept window");
    }
    out
}

#[must_use]
pub(crate) fn released(released: &Released) -> String {
    let mut out = String::new();
    optional(&mut out, "pid", released.pid.map(|pid| pid.to_string()).as_deref());
    optional(&mut out, "process", released.liveness.map(|liveness| liveness.to_string()).as_deref());
    if released.resumed {
        line(&mut out, "resumed", "sent SIGCONT to a process the adapter left stopped");
    }
    line(&mut out, "ended", if released.terminated { "program ended" } else { "program left running" });
    if released.liveness == Some(Liveness::Stopped) {
        line(&mut out, "warning", "process still stopped");
    }
    out
}

fn frames(out: &mut String, listed: &[Frame]) {
    for (external, run) in &listed.iter().chunk_by(|held| held.external) {
        let run = run.collect_vec();
        match (external, run.as_slice()) {
            (true, [first, .., last]) => line(out, &format!("frames {}-{}", first.index, last.index), "external, no source"),
            (true, [_] | []) | (false, _) => run.into_iter().for_each(|held| frame(out, held)),
        }
    }
}

fn frame(out: &mut String, held: &Frame) {
    let place = held.file.as_ref().map_or_else(|| "no source".to_owned(), |file| format!("{file}:{}", held.line));
    let marker = if held.external { " (external)" } else { "" };
    line(out, &format!("frame {}", held.index), &format!("{} {place}{marker}", held.name));
}

fn variable(out: &mut String, label: &str, held: &Variable) {
    let kind = held.kind.as_ref().map_or_default(|kind| format!(" ({kind})"));
    let reference = if held.reference > 0 { format!(" ref {}", held.reference) } else { String::new() };
    line(out, &format!("{label} {}{kind}", held.name), &format!("{}{reference}", held.value));
}

fn placed(out: &mut String, label: &str, held: &Placed) {
    let place = format!("{}:{}", held.file, held.line);
    let parts = [
        Some(if held.verified { "bound".to_owned() } else { "not bound".to_owned() }),
        held.bound_line.filter(|bound| u32::try_from(*bound).ok() != Some(held.line)).map(|bound| format!("moved to line {bound}")),
        held.condition.as_ref().map(|condition| format!("if {condition}")),
        held.hit.as_ref().map(|hit| format!("hit {hit}")),
        held.log.as_ref().map(|log| format!("log {log}")),
        (held.hits > 0).then(|| format!("stopped {} times", held.hits)),
        held.message.clone(),
    ];
    line(out, label, &format!("{place}, {}", parts.into_iter().flatten().join(", ")));
}

fn optional(out: &mut String, label: &str, value: Option<&str>) {
    if let Some(value) = value {
        line(out, label, value);
    }
}

fn line(out: &mut String, label: &str, value: &str) {
    out.push_str(label);
    out.push_str(": ");
    out.push_str(&value.replace('\n', " "));
    out.push('\n');
}
