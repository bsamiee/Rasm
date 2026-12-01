use core::{fmt, iter};
use std::borrow::Cow;

use itertools::Itertools as _;
use rmcp::ErrorData;
use rmcp::handler::server::tool::IntoCallToolResult;
use rmcp::model::{CallToolResponse, CallToolResult, ContentBlock, JsonObject};
use serde::Serialize;
use serde_json::Value;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, derive_more::Display)]
#[display("{tool} {}", Value::Object(given.clone()))]
pub struct Call {
    pub tool: Cow<'static, str>,
    pub given: JsonObject,
}

impl Call {
    pub fn new(tool: impl Into<Cow<'static, str>>, given: &impl Serialize) -> Result<Self, serde_path_to_error::Error<serde_json::Error>> {
        let encoded = serde_path_to_error::serialize(given, serde_json::value::Serializer)?;
        serde_path_to_error::deserialize(encoded).map(|object| Self { tool: tool.into(), given: object })
    }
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

#[derive(Debug)]
pub struct Report {
    pub rows: Vec<Row>,
}

impl Report {
    #[must_use]
    pub fn text(&self) -> String {
        const PAGE: usize = 6000;
        fn deepest(rows: &[Row]) -> usize { rows.iter().map(|row| row.cut.map_or(0, |cut| cut.saturating_add(1)).max(deepest(&row.rows))).max().unwrap_or_default() }
        let last = deepest(&self.rows);
        let whole = (0..=last).map(|level| Self::print(&self.rows, 0, level, usize::MAX, 0).join("\n")).find(|text| text.len() < PAGE);
        whole.unwrap_or_else(|| Self::print(&self.rows, 0, last, PAGE, 0).join("\n"))
    }

    fn print(rows: &[Row], depth: usize, level: usize, budget: usize, used: usize) -> Vec<String> {
        let indent = "  ".repeat(depth);
        let shown = rows.iter().filter(|row| row.cut.is_none_or(|cut| cut >= level)).enumerate().scan(used, |spent, (at, row)| {
            let heading = iter::chain(Some(row.head.join(" ")).filter(|head| !head.is_empty()), row.value.clone()).join(": ");
            let stated = iter::once(heading).chain(row.facts.iter().cloned()).filter(|part| !part.is_empty()).join(", ");
            let written = iter::once(stated).chain(row.call.as_ref().map(ToString::to_string)).join(" - ");
            let line = (!written.is_empty()).then(|| format!("{indent}{}", written.replace('\n', &format!("\n{indent}  "))));
            let cost = spent.saturating_add(line.as_ref().map_or(0, |line| line.len().saturating_add(1)));
            let lines = (at == 0 || cost <= budget).then(|| iter::chain(line, Self::print(&row.rows, depth.saturating_add(1), level, budget, cost)).collect_vec())?;
            *spent = spent.saturating_add(lines.iter().map(|text| text.len().saturating_add(1)).sum());
            Some(lines)
        });
        let printed = shown.collect_vec();
        let more = (printed.len() < rows.len()).then(|| format!("{indent}more: {}", rows.len() - printed.len()));
        printed.into_iter().flatten().chain(more).collect()
    }
}

impl FromIterator<Row> for Report {
    fn from_iter<T>(iter: T) -> Self
    where T: IntoIterator<Item = Row> {
        Self { rows: iter.into_iter().collect() }
    }
}

impl IntoCallToolResult for Report {
    fn into_call_tool_result(self) -> Result<CallToolResponse, ErrorData> { Ok(CallToolResult::success(vec![ContentBlock::text(self.text())]).into()) }
}
