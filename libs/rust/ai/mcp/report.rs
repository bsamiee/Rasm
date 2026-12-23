use core::cell::LazyCell;
use core::ops::ControlFlow;
use core::{fmt, iter};
use std::borrow::Cow;
use std::collections::BTreeSet;

use itertools::Itertools as _;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::ErrorData;
use rmcp::handler::server::tool::IntoCallToolResult;
use rmcp::model::{CallToolResponse, CallToolResult, ContentBlock, JsonObject, Tool, object};
use serde::Serialize;

// --- [VALUES] --------------------------------------------------------------------------

const BUDGET: usize = 6000;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, derive_more::Display)]
#[display(
    "{name} {}",
    serde_json::to_string(arguments).map_err(|source| {
        tracing::debug!({ EXCEPTION_MESSAGE } = %std::error::Report::new(source), "could not encode report arguments");
        fmt::Error
    })?
)]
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
    pub head: String,
    pub value: Option<String> = None,
    pub facts: Vec<String> = Vec::new(),
    pub call: Option<Call> = None,

    pub rows: Vec<Self> = Vec::new(),
    pub cut: Option<usize> = None,
}

impl Row {
    pub fn new(head: impl IntoIterator<Item: fmt::Display>) -> Self { Self { head: head.into_iter().join(" "), .. } }

    pub fn value(self, value: impl fmt::Display) -> Self { Self { value: Some(value.to_string()), ..self } }

    pub fn facts(mut self, facts: impl IntoIterator<Item: fmt::Display>) -> Self {
        self.facts.extend(facts.into_iter().map(|fact| fact.to_string()));
        self
    }

    pub fn call(self, call: Call) -> Self { Self { call: Some(call), ..self } }

    pub fn rows(self, rows: impl IntoIterator<Item = Self>) -> Self { Self { rows: rows.into_iter().collect(), ..self } }

    pub fn cut(self, level: usize) -> Self { Self { cut: Some(level), ..self } }

    pub fn page<K>(self, rows: impl IntoIterator<Item = (K, Self)>, next: impl Fn(Option<&K>) -> Call) -> (Self, Option<K>) {
        let (shown, cursor, _) = rows
            .into_iter()
            .try_fold((Vec::new(), None, 0), |(mut shown, cursor, used), (key, row)| {
                let call = next(Some(&key));
                let total = row.measure(1) + used;
                match cursor {
                    Some(_) if total.saturating_add(self.line("", Some(&call)).as_deref().map_or(0, width)) > BUDGET => ControlFlow::Break((shown, cursor, used)),
                    _ => {
                        shown.push(row);
                        ControlFlow::Continue((shown, Some((key, call)), total))
                    }
                }
            })
            .into_value();
        let (kept, call) = cursor.map_or_else(|| (None, next(None)), |(key, call)| (Some(key), call));
        (Self { call: Some(call), rows: shown, ..self }, kept)
    }

    fn line(&self, indent: &str, call: Option<&Call>) -> Option<String> {
        let heading = iter::chain(Some(self.head.as_str()), self.value.as_deref().map(str::trim_end)).filter(|part| !part.is_empty()).join(": ");
        let summary = iter::chain([heading.as_str()], self.facts.iter().map(|fact| fact.trim_end())).filter(|part| !part.is_empty()).join(", ");
        let call = call.map(ToString::to_string);
        let text = iter::chain(Some(summary.as_str()).filter(|part| !part.is_empty()), call.as_deref()).join(" - ");
        Some(text.lines().join(&format!("\n{indent}  "))).filter(|joined| !joined.is_empty()).map(|joined| format!("{indent}{joined}"))
    }

    fn measure(&self, depth: usize) -> usize {
        let line = self.line(&"  ".repeat(depth), self.call.as_ref());
        let child_depth = depth + usize::from(line.is_some());
        line.as_deref().map_or(0, width) + self.rows.iter().map(|row| row.measure(child_depth)).sum::<usize>()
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
        let mut levels = BTreeSet::from([0]);
        let cells = Cell::layout(&self.rows, 0, &mut levels);
        let level = levels.iter().copied().find(|&level| Cell::render(&cells, 0, level, None, 0, &mut |_| {}) <= BUDGET);
        let (level, budget) = level.map_or_else(|| (levels.last().copied().unwrap_or_default(), Some(BUDGET)), |level| (level, None));
        let mut text = String::new();
        Cell::render(&cells, 0, level, budget, 0, &mut |line| {
            (!text.is_empty()).then(|| text.push('\n'));
            text.push_str(line);
        });
        text.shrink_to(BUDGET * char::MAX.len_utf8());
        Ok(CallToolResult::success(vec![ContentBlock::text(text)]).into())
    }
}

struct Cell {
    line: Option<String>,
    cost: usize,
    cut: Option<usize>,
    children: Vec<Self>,
}

impl Cell {
    fn layout(rows: &[Row], depth: usize, levels: &mut BTreeSet<usize>) -> Vec<Self> {
        let indent = LazyCell::new(|| "  ".repeat(depth));
        rows.iter()
            .map(|row| {
                levels.extend(row.cut.and_then(|cut| cut.checked_add(1)));
                let line = row.line(&indent, row.call.as_ref());
                let cost = line.as_deref().map_or(0, width);
                let children = Self::layout(&row.rows, depth + usize::from(line.is_some()), levels);
                Self { line, cost, cut: row.cut, children }
            })
            .collect()
    }

    fn render(cells: &[Self], depth: usize, level: usize, budget: Option<usize>, used: usize, emit: &mut impl FnMut(&str)) -> usize {
        let shown = cells.iter().filter(|cell| cell.cut.is_none_or(|cut| cut >= level)).enumerate().scan(used, |tally, (at, cell)| {
            let cost = *tally + cell.cost;
            (at == 0 || budget.is_none_or(|limit| cost <= limit)).then_some(())?;
            cell.line.as_deref().into_iter().for_each(&mut *emit);
            *tally = Self::render(&cell.children, depth + usize::from(cell.line.is_some()), level, budget, cost, emit);
            Some(*tally)
        });
        let (count, tally) = shown.enumerate().last().map_or((0, used), |(index, tally)| (index + 1, tally));
        let hidden = cells.len() - count;
        tally
            + (hidden > 0).then(|| format!("{}more: {hidden} rows past the answer budget", "  ".repeat(depth))).map_or(0, |more| {
                emit(&more);
                width(&more)
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn width(line: &str) -> usize { line.chars().count() + 1 }
