use core::error::Error;
use core::fmt;
#[cfg(feature = "app")]
use core::str::Utf8Error;
#[cfg(feature = "app")]
use std::borrow::Cow;
use std::error::Report;

#[cfg(feature = "app")]
use itertools::Itertools as _;
#[cfg(feature = "app")]
use jsonschema::{ValidationError, paths::Location};
#[cfg(feature = "app")]
use nonempty_collections::NEVec;
use rmcp::handler::server::tool::IntoCallToolResult;
use rmcp::model::{CallToolResponse, CallToolResult, ConstString as _, ContentBlock, ErrorCode, ListResourcesRequestMethod};
#[cfg(feature = "app")]
use rmcp::model::{ElicitationAction, ListResourceTemplatesRequestMethod};
use rmcp::{ErrorData, ServiceError};
use serde::Serialize;
#[cfg(feature = "app")]
use serde::de::value;
#[cfg(feature = "app")]
use serde_json::Value;

use crate::Call;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Remedy: Error {
    fn next(&self) -> Option<Next>;

    fn code(&self) -> ErrorCode { ErrorCode::INTERNAL_ERROR }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

#[cfg(feature = "app")]
const REQUEST_STATE: &str = "requestState";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Serialize, derive_more::Display)]
#[display(rename_all = "snake_case")]
#[serde(rename_all = "snake_case")]
pub enum Next {
    Retry,
    #[display("retry without {_0}")]
    Without(&'static str),
    Method(&'static str),
    Call(Call),
}

#[derive(Serialize, derive_more::Display)]
#[display(bound(E: Error))]
#[display("{}{}", Report::new(error), fmt::from_fn(|formatter| next.as_ref().map_or(Ok(()), |next| write!(formatter, "\nnext: {next}"))))]
struct Failure<'error, E> {
    #[serde(flatten)]
    error: &'error E,
    #[serde(skip_serializing_if = "Option::is_none")]
    next: Option<Next>,
}

#[derive(Debug, derive_more::From)]
pub struct ToolError<E>(pub E);

impl<E> From<ToolError<E>> for ErrorData
where E: Remedy + Serialize
{
    fn from(ToolError(error): ToolError<E>) -> Self {
        let failure = Failure { error: &error, next: error.next() };
        serde_json::to_value(&failure).map_or_else(fail, |data| Self::new(error.code(), failure.to_string(), Some(data)))
    }
}

impl<E> IntoCallToolResult for ToolError<E>
where E: Remedy
{
    fn into_call_tool_result(self) -> Result<CallToolResponse, ErrorData> {
        let failure = Failure { error: &self.0, next: self.0.next() };
        Ok(CallToolResult::error(vec![ContentBlock::text(failure.to_string())]).into())
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[cfg(feature = "app")]
#[derive(Debug, thiserror::Error)]
pub enum Violation {
    #[error("not a parameter, nearest {}", nearest.iter().format(", "))]
    Unexpected { nearest: Vec<String> },
    #[error("taken with other arguments only")]
    Excluded,
    #[error(transparent)]
    Invalid(ValidationError<'static>),
}

#[derive(Debug, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
pub enum McpError {
    #[cfg(feature = "app")]
    #[error("resource {pattern} unroutable")]
    Route {
        pattern: String,
        #[serde(skip)]
        source: matchit::InsertError,
    },
    #[cfg(feature = "app")]
    #[error("resource template {template} expression {{{expression}}} unroutable, routable: {{x}}, {{/x}}, {{.x}}, {{?x}}, {{&x}}, final {{+x}}")]
    Template { template: String, expression: String },
    #[cfg(feature = "app")]
    #[error("tool {tool} name invalid")]
    ToolName { tool: Cow<'static, str> },
    #[cfg(feature = "app")]
    #[error("tool {tool} input schema uncompilable")]
    Schema {
        tool: Cow<'static, str>,
        #[serde(skip)]
        source: ValidationError<'static>,
    },
    #[cfg(feature = "app")]
    #[error("tool {tool} input schema properties malformed")]
    Properties {
        tool: Cow<'static, str>,
        #[serde(skip)]
        source: serde_path_to_error::Error<serde_json::Error>,
    },
    #[cfg(feature = "app")]
    #[error("completion prompt {prompt} undeclared")]
    Completion { prompt: String },
    #[cfg(feature = "app")]
    #[error("{} declarations refused{}", errors.len(), fmt::from_fn(|formatter| errors.iter().try_for_each(|error| write!(formatter, "\n  {}", Report::new(error)))))]
    Declarations {
        #[serde(skip)]
        errors: NEVec<Self>,
    },
    #[cfg(feature = "app")]
    #[error("tool {tool} not found, nearest {}", nearest.iter().format(", "))]
    ToolNotFound { tool: Cow<'static, str>, nearest: Vec<Cow<'static, str>> },
    #[cfg(feature = "app")]
    #[error("{tool} arguments refused{}", fmt::from_fn(|formatter| violations.iter().try_for_each(|(at, violation)| match at {
        root if root.is_empty() => write!(formatter, "\n  {violation}"),
        at => write!(formatter, "\n  {at}: {violation}"),
    })))]
    Arguments {
        tool: Cow<'static, str>,
        #[serde(skip)]
        violations: NEVec<(Location, Violation)>,
    },
    #[error("resource {uri} not found")]
    ResourceNotFound { uri: String },
    #[cfg(feature = "app")]
    #[error("resource {uri} variable not UTF-8")]
    Encoding {
        uri: String,
        #[serde(skip)]
        source: Utf8Error,
    },
    #[cfg(feature = "app")]
    #[error("resource {uri} variables break template")]
    Variables {
        uri: String,
        #[serde(skip)]
        source: serde_path_to_error::Error<value::Error>,
    },
    #[cfg(feature = "app")]
    #[error("{REQUEST_STATE} matches no paused call")]
    RequestState,
    #[error("server stopping")]
    Stopping,
    #[error("task {task} owned by another connection")]
    Task { task: String },
    #[cfg(feature = "app")]
    #[error("elicitation {}", match action {
        ElicitationAction::Accept => "accepted empty",
        ElicitationAction::Decline => "declined",
        _ => "cancelled",
    })]
    Elicitation { action: ElicitationAction },
    #[cfg(feature = "app")]
    #[error("client elicitation unsupported")]
    Unsupported,
    #[cfg(feature = "app")]
    #[error("elicitation abandoned")]
    Abandoned,
    #[cfg(feature = "app")]
    #[error("elicitation form schema invalid")]
    Form {
        #[serde(skip)]
        source: serde_json::Error,
    },
    #[cfg(feature = "app")]
    #[error("elicitation answer breaks form")]
    Answer {
        data: Value,
        #[serde(skip)]
        source: serde_path_to_error::Error<serde_json::Error>,
    },
    #[cfg(feature = "app")]
    #[error("elicitation undelivered")]
    Service {
        #[serde(skip)]
        source: ServiceError,
    },
}

#[cfg(feature = "stdio")]
#[derive(Debug, Clone, Copy, derive_more::Display)]
pub enum Attachment {
    #[display("controlling terminal unreleased")]
    Terminal,
    #[display("standard streams unattached")]
    Streams,
}

#[cfg(feature = "stdio")]
#[derive(Debug, thiserror::Error)]
pub enum StdioError {
    #[error("{attachment}")]
    Attachment { attachment: Attachment, source: std::io::Error },
    #[error("MCP initialize failed")]
    Initialize { source: Box<rmcp::service::ServerInitializeError> },
}

#[cfg(feature = "stdio")]
impl From<StdioError> for sysexits::ExitCode {
    fn from(value: StdioError) -> Self {
        match value {
            StdioError::Attachment { attachment: _, source } => source.into(),
            StdioError::Initialize { source: _ } => Self::Protocol,
        }
    }
}

impl From<McpError> for ErrorData {
    fn from(value: McpError) -> Self { ToolError(value).into() }
}

impl Remedy for McpError {
    fn next(&self) -> Option<Next> { classify(self).1 }

    fn code(&self) -> ErrorCode { classify(self).0 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fn classify(error: &McpError) -> (ErrorCode, Option<Next>) {
    match error {
        McpError::ResourceNotFound { uri: _ } => (ErrorCode::RESOURCE_NOT_FOUND, Some(Next::Method(ListResourcesRequestMethod::VALUE))),
        McpError::Task { task: _ } => (ErrorCode::INVALID_PARAMS, None),
        McpError::Stopping => (ErrorCode::INTERNAL_ERROR, Some(Next::Retry)),
        #[cfg(feature = "app")]
        McpError::ToolNotFound { tool: _, nearest: _ } | McpError::Encoding { uri: _, source: _ } => (ErrorCode::INVALID_PARAMS, None),
        #[cfg(feature = "app")]
        McpError::Arguments { tool: _, violations: _ } => (ErrorCode::INVALID_PARAMS, Some(Next::Retry)),
        #[cfg(feature = "app")]
        McpError::Variables { uri: _, source: _ } => (ErrorCode::INVALID_PARAMS, Some(Next::Method(ListResourceTemplatesRequestMethod::VALUE))),
        #[cfg(feature = "app")]
        McpError::RequestState => (ErrorCode::INVALID_PARAMS, Some(Next::Without(REQUEST_STATE))),
        #[cfg(feature = "app")]
        McpError::Elicitation { action: ElicitationAction::Decline } | McpError::Unsupported | McpError::Form { source: _ } => (ErrorCode::INTERNAL_ERROR, None),
        #[cfg(feature = "app")]
        McpError::Elicitation { action: _ } | McpError::Abandoned | McpError::Answer { data: _, source: _ } | McpError::Service { source: _ } => (ErrorCode::INTERNAL_ERROR, Some(Next::Retry)),
        #[cfg(feature = "app")]
        McpError::Route { pattern: _, source: _ }
        | McpError::Template { template: _, expression: _ }
        | McpError::ToolName { tool: _ }
        | McpError::Schema { tool: _, source: _ }
        | McpError::Properties { tool: _, source: _ }
        | McpError::Completion { prompt: _ }
        | McpError::Declarations { errors: _ } => (ErrorCode::INTERNAL_ERROR, None),
    }
}

#[must_use]
pub fn fail(error: impl Error) -> ErrorData { ErrorData::internal_error(Report::new(error).to_string(), None) }

#[must_use]
pub fn refuse(error: ServiceError) -> ErrorData {
    match error {
        ServiceError::McpError(data) => data,
        other => fail(other),
    }
}
