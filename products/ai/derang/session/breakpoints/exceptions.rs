use core::iter;
use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap};

use dap_types::{ExceptionBreakMode, ExceptionFilterOptions, ExceptionOptions, ExceptionPathSegment, SetExceptionBreakpointsArguments, requests};
use itertools::{Either, Itertools as _};
use rasm_mcp::report::Row;
use schemars::JsonSchema;
use serde::de::IntoDeserializer as _;
use serde::{Deserialize, Serialize};

use super::{Binding, Core, Debuggee};
use crate::errors::{DerangError, Fault};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub(crate) struct ExceptionFilter {
    #[schemars(description = "Exception filter the adapter declares, as breakpoints lists them")]
    pub(crate) filter: String,
    #[schemars(description = "Stop only when this expression is true for the exception, or for Python only for this exception type, as ZeroDivisionError")]
    pub(crate) condition: Option<String>,
}

impl TryFrom<&ExceptionFilter> for ExceptionOptions {
    type Error = Fault;

    fn try_from(ExceptionFilter { filter, condition }: &ExceptionFilter) -> Result<Self, Fault> {
        let raise = DebugpyFilter::deserialize(filter.as_str().into_deserializer()).map_err(|source| Fault::Unconditioned { filter: filter.clone(), source })?;
        let break_mode = match raise {
            DebugpyFilter::Raised => ExceptionBreakMode::Always,
            DebugpyFilter::Uncaught => ExceptionBreakMode::Unhandled,
            DebugpyFilter::UserUnhandled => ExceptionBreakMode::UserUnhandled,
        };
        let path = iter::chain(["Python Exceptions"], condition.as_deref()).map(|name| ExceptionPathSegment { negate: None, names: vec![name.to_owned()] });
        Ok(Self { path: Some(path.collect()), break_mode })
    }
}

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "camelCase")]
enum DebugpyFilter {
    Raised,
    Uncaught,
    UserUnhandled,
}

#[derive(Debug, Default)]
pub(super) struct ExceptionBindings {
    pub(super) sent: Option<Vec<ExceptionFilter>>,
    pub(super) caught: BTreeMap<String, Binding>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn effective<'filters>(session: &Core, debuggee: &Debuggee, stated: Option<&'filters [ExceptionFilter]>) -> Cow<'filters, [ExceptionFilter]> {
    let declared = debuggee.capabilities.exception_breakpoint_filters.iter().flatten();
    let defaults =
        || declared.filter(|filter| session.start.language.arms_by_default(&session.start.target, filter)).map(|filter| ExceptionFilter { filter: filter.filter.clone(), condition: None }).collect();
    stated.map_or_else(|| Cow::Owned(defaults()), Cow::Borrowed)
}

pub(super) fn admit(debuggee: &Debuggee, stated: &[ExceptionFilter]) -> Result<(), Fault> {
    let declared = debuggee.capabilities.exception_breakpoint_filters.iter().flatten().map(|held| &held.filter);
    let mut unknown = stated.iter().map(|held| &held.filter).filter(|filter| !declared.clone().contains(filter)).peekable();
    unknown.peek().is_none().ok_or_else(|| Fault::Absent { given: unknown.join(", "), held: declared.clone().cloned().collect() })?;
    let conditioned = stated.iter().any(|held| held.condition.is_some()) && debuggee.capabilities.supports_exception_options != Some(true);
    require!(debuggee, supports_exception_filter_options, conditioned)
}

pub(super) async fn apply(session: &Core, index: usize, debuggee: &Debuggee, filters: Vec<ExceptionFilter>) -> Result<(), DerangError> {
    let (plain, conditioned): (Vec<_>, Vec<_>) = filters.iter().partition(|own| own.condition.is_none());
    let (filter_options, exception_options) = match (conditioned.is_empty(), debuggee.capabilities.supports_exception_filter_options) {
        (true, _) => (None, None),
        (false, Some(true)) => (Some(conditioned.iter().map(|own| ExceptionFilterOptions { filter_id: own.filter.clone(), condition: own.condition.clone(), mode: None }).collect()), None),
        (false, Some(false) | None) => (None, Some(iter::chain(plain.iter().copied(), conditioned.iter().copied()).map(ExceptionOptions::try_from).collect::<Result<_, _>>()?)),
    };
    let names = plain.iter().filter(|_| exception_options.is_none()).map(|own| own.filter.clone()).collect();
    let asked = SetExceptionBreakpointsArguments { filters: names, filter_options, exception_options };
    let keys = iter::chain(plain, conditioned).map(|own| own.filter.clone()).collect_vec();
    session.state.send_modify(|held| {
        let program = held.registry.programs.entry(index).or_default();
        program.changing = Some(HashMap::new());
        program.exceptions.sent = None;
    });
    let answers = debuggee.connection.request::<requests::SetExceptionBreakpoints>(asked).await?.breakpoints.unwrap_or_default();
    session.state.send_modify(|held| {
        let program = held.registry.programs.entry(index).or_default();
        let caught = program.answers(keys, answers).collect();
        program.exceptions = ExceptionBindings { sent: Some(filters), caught };
    });
    Ok(())
}

pub(super) fn rows(debuggee: &Debuggee, armed: &[ExceptionFilter], state: Option<&ExceptionBindings>) -> impl Iterator<Item = Row> {
    debuggee.capabilities.exception_breakpoint_filters.iter().flatten().map(move |declared| {
        let placed = state.and_then(|known| known.caught.get(&declared.filter));
        let armed = armed.iter().find(|own| own.filter == declared.filter);
        let value = match (armed, placed) {
            (None, _) => Either::Left("unarmed"),
            (Some(_), None) => Either::Left("armed"),
            (Some(_), Some(placed)) => Either::Right(placed.state),
        };
        let condition = armed.and_then(|own| own.condition.as_ref()).map(|held| format!("if {held}"));
        let facts = [condition, placed.and_then(|held| held.message.clone()), declared.condition_description.as_ref().filter(|_| armed.is_none()).map(|form| format!("condition as {form}"))];
        Row::new(["exception", declared.filter.as_str()]).value(value).facts(facts.into_iter().flatten())
    })
}
