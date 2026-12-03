use core::num::NonZero;
use core::{fmt, iter};
use std::borrow::Cow;
use std::collections::BTreeSet;

use itertools::Itertools as _;
use rmcp::ErrorData;
use rmcp::handler::server::tool::IntoCallToolResult;
use rmcp::model::{CallToolResponse, CallToolResult, ContentBlock, JsonObject, Tool, object};
use serde::Serialize;
use serde_json::Value;

use crate::error::fail;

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
}

#[derive(derive_more::Debug)]
pub struct Report {
    rows: Vec<Row>,
    #[debug(skip)]
    rest: Option<Box<dyn Fn(usize) -> Call + Send + Sync>>,
}

impl Report {
    #[must_use]
    pub fn rest(self, rest: impl Fn(usize) -> Call + Send + Sync + 'static) -> Self { Self { rest: Some(Box::new(rest)), ..self } }

    #[must_use]
    pub fn render(&self, budget: NonZero<usize>) -> String {
        type Rest<'rest> = Option<&'rest (dyn Fn(usize) -> Call + Send + Sync)>;
        fn gather_levels(rows: &[Row]) -> BTreeSet<usize> { rows.iter().flat_map(|row| iter::chain(row.cut.map(|cut| cut + 1), gather_levels(&row.rows))).collect() }
        fn print(rows: &[Row], rest: Rest<'_>, depth: usize, level: usize, budget: Option<NonZero<usize>>, used: usize) -> (Vec<String>, usize) {
            let indent = "  ".repeat(depth);
            let shown = rows.iter().filter(|row| row.cut.is_none_or(|cut| cut >= level)).enumerate().scan(used, |tally, (at, row)| {
                let head = row.head.join(" ");
                let heading = iter::chain(Some(head.as_str()), row.value.as_deref().map(str::trim_end)).filter(|part| !part.is_empty()).join(": ");
                let summary = iter::once(heading.as_str()).chain(row.facts.iter().map(|fact| fact.trim_end())).filter(|part| !part.is_empty()).join(", ");
                let call = row.call.as_ref().map(ToString::to_string);
                let text = iter::chain(Some(summary.as_str()).filter(|part| !part.is_empty()), call.as_deref()).join(" - ");
                let line = Some(text.lines().join(&format!("\n{indent}  "))).filter(|joined| !joined.is_empty()).map(|joined| format!("{indent}{joined}"));
                let cost = *tally + line.as_ref().map_or(0, |own| own.chars().count() + 1);
                let fits = at == 0 || budget.is_none_or(|limit| cost <= limit.get());
                let (nested, total) = fits.then(|| print(&row.rows, None, depth + usize::from(line.is_some()), level, budget, cost))?;
                *tally = total;
                Some((iter::chain(line, nested).collect_vec(), total))
            });
            let blocks = shown.collect_vec();
            let tally = blocks.last().map_or(used, |(_, total)| *total);
            let hidden = rows.len() - blocks.len();
            let more = (hidden > 0).then(|| rest.map_or_else(|| format!("{indent}more: {hidden} rows past the answer budget"), |rest| format!("{indent}more: {hidden} rows - {}", rest(blocks.len()))));
            let total = tally + more.as_ref().map_or(0, |line| line.chars().count() + 1);
            (blocks.into_iter().flat_map(|(lines, _)| lines).chain(more).collect(), total)
        }
        let levels = gather_levels(&self.rows);
        let rest = self.rest.as_deref();
        let fitting = iter::once(0).chain(levels.iter().copied()).map(|level| print(&self.rows, rest, 0, level, None, 0)).find(|(_, used)| *used <= budget.get());
        let (lines, _) = fitting.unwrap_or_else(|| print(&self.rows, rest, 0, levels.last().copied().unwrap_or_default(), Some(budget), 0));
        lines.join("\n")
    }
}

impl FromIterator<Row> for Report {
    fn from_iter<T>(iter: T) -> Self
    where T: IntoIterator<Item = Row> {
        Self { rows: iter.into_iter().collect(), rest: None }
    }
}

impl IntoCallToolResult for Report {
    fn into_call_tool_result(self) -> Result<CallToolResponse, ErrorData> {
        BUDGET.try_get().map(|budget| CallToolResponse::from(CallToolResult::success(vec![ContentBlock::text(self.render(budget))]))).map_err(fail)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

tokio::task_local! {
    pub(crate) static BUDGET: NonZero<usize>;
}
