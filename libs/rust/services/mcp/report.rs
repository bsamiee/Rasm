use core::{fmt, iter, slice};
use std::borrow::Cow;
use std::collections::BTreeSet;

use itertools::Itertools as _;
use rmcp::ErrorData;
use rmcp::handler::server::tool::IntoCallToolResult;
use rmcp::model::{CallToolResponse, CallToolResult, ContentBlock, JsonObject, Tool, object};
use serde::Serialize;
use serde_json::Value;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUDGET: usize = 6000;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, derive_more::Display)]
#[display("{name} {}", Value::Object(arguments.clone()))]
pub struct Call {
    pub name: Cow<'static, str>,
    pub arguments: JsonObject,
}

impl Call {
    pub fn new(tool: fn() -> Tool, arguments: &impl Serialize) -> Self { Self { name: tool().name, arguments: object(serde_json::json!(arguments)) } }
}

#[derive(Debug, Default)]
#[must_use]
pub struct Row {
    pub head: Vec<String>,
    pub value: Option<String>,
    pub facts: Vec<String>,
    pub call: Option<Call>,
    pub rows: Vec<Self>,
    pub cut: Option<usize>,
}

impl Row {
    pub fn new(head: impl IntoIterator<Item: fmt::Display>) -> Self { Self { head: head.into_iter().map(|part| part.to_string()).collect(), ..Self::default() } }

    pub fn value(self, value: impl fmt::Display) -> Self { Self { value: Some(value.to_string()), ..self } }

    pub fn facts(self, facts: impl IntoIterator<Item: fmt::Display>) -> Self { Self { facts: iter::chain(self.facts, facts.into_iter().map(|fact| fact.to_string())).collect(), ..self } }

    pub fn call(self, call: Call) -> Self { Self { call: Some(call), ..self } }

    pub fn rows(self, rows: impl IntoIterator<Item = Self>) -> Self { Self { rows: rows.into_iter().collect(), ..self } }

    pub fn cut(self, level: usize) -> Self { Self { cut: Some(level), ..self } }

    pub fn page<K>(mut self, rows: impl IntoIterator<Item = (K, Self)>, next: impl Fn(Option<&K>) -> Call) -> (Self, Option<K>) {
        self.rows.clear();
        let (mut kept, mut used) = (None, 0);
        for (key, row) in rows {
            let call = next(Some(&key));
            let heading = self.line("", Some(&call));
            let (_, total) = print(slice::from_ref(&row), 1, 0, None, used);
            if kept.is_some() && total.saturating_add(heading.as_deref().map_or(0, width)) > BUDGET {
                break;
            }
            self.rows.push(row);
            self.call = Some(call);
            (kept, used) = (Some(key), total);
        }
        if kept.is_none() {
            self.call = Some(next(None));
        }
        (self, kept)
    }

    fn line(&self, indent: &str, call: Option<&Call>) -> Option<String> {
        let head = self.head.join(" ");
        let heading = iter::chain(Some(head.as_str()), self.value.as_deref().map(str::trim_end)).filter(|part| !part.is_empty()).join(": ");
        let summary = iter::chain([heading.as_str()], self.facts.iter().map(|fact| fact.trim_end())).filter(|part| !part.is_empty()).join(", ");
        let call = call.map(ToString::to_string);
        let text = iter::chain(Some(summary.as_str()).filter(|part| !part.is_empty()), call.as_deref()).join(" - ");
        Some(text.lines().join(&format!("\n{indent}  "))).filter(|joined| !joined.is_empty()).map(|joined| format!("{indent}{joined}"))
    }
}

#[derive(Debug)]
pub struct Report {
    rows: Vec<Row>,
}

impl FromIterator<Row> for Report {
    fn from_iter<T>(iter: T) -> Self
    where T: IntoIterator<Item = Row> {
        Self { rows: iter.into_iter().collect() }
    }
}

impl IntoCallToolResult for Report {
    fn into_call_tool_result(self) -> Result<CallToolResponse, ErrorData> {
        fn gather_levels(rows: &[Row]) -> BTreeSet<usize> { rows.iter().flat_map(|row| iter::chain(row.cut.map(|cut| cut + 1), gather_levels(&row.rows))).collect() }
        let levels = gather_levels(&self.rows);
        let fitting = iter::once(0).chain(levels.iter().copied()).map(|level| print(&self.rows, 0, level, None, 0)).find(|(_, used)| *used <= BUDGET);
        let (lines, _) = fitting.unwrap_or_else(|| print(&self.rows, 0, levels.last().copied().unwrap_or_default(), Some(BUDGET), 0));
        Ok(CallToolResult::success(vec![ContentBlock::text(lines.join("\n"))]).into())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn width(line: &str) -> usize { line.chars().count() + 1 }

fn print(rows: &[Row], depth: usize, level: usize, budget: Option<usize>, used: usize) -> (Vec<String>, usize) {
    let indent = "  ".repeat(depth);
    let shown = rows.iter().filter(|row| row.cut.is_none_or(|cut| cut >= level)).enumerate().scan(used, |tally, (at, row)| {
        let line = row.line(&indent, row.call.as_ref());
        let cost = *tally + line.as_deref().map_or(0, width);
        let fits = at == 0 || budget.is_none_or(|limit| cost <= limit);
        let (nested, total) = fits.then(|| print(&row.rows, depth + usize::from(line.is_some()), level, budget, cost))?;
        *tally = total;
        Some((iter::chain(line, nested).collect_vec(), total))
    });
    let blocks = shown.collect_vec();
    let tally = blocks.last().map_or(used, |(_, total)| *total);
    let hidden = rows.len() - blocks.len();
    let more = (hidden > 0).then(|| format!("{indent}more: {hidden} rows past the answer budget"));
    let total = tally + more.as_deref().map_or(0, width);
    (blocks.into_iter().flat_map(|(lines, _)| lines).chain(more).collect(), total)
}
