use core::error::Error;
use core::fmt;
use std::error::Report;

use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::handler::server::tool::IntoCallToolResult;
use rmcp::model::{CallToolResponse, CallToolResult, ConstString as _, ContentBlock, ErrorCode, ListResourcesRequestMethod};
use rmcp::{ErrorData, ServiceError};
use serde::Serialize;

use crate::report::Call;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Remedy: Error {
    fn next(&self) -> Option<Next>;

    fn code(&self) -> ErrorCode { ErrorCode::INTERNAL_ERROR }
}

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
        let data = serde_json::to_value(&failure).inspect_err(|source| {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(source), "could not encode tool error data");
        });
        Self::new(error.code(), failure.to_string(), data.ok())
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

#[derive(Debug, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
#[non_exhaustive]
pub enum McpError {
    #[error("resource {uri} not found")]
    ResourceNotFound { uri: String },
    #[error("server stopping")]
    Stopping,
    #[error("task {task} owned by another connection")]
    Task { task: String },
    #[cfg(feature = "routing")]
    #[error(transparent)]
    #[serde(untagged)]
    Router(#[from] crate::routing::RouterError),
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
#[non_exhaustive]
pub enum StdioError {
    #[error("{attachment}")]
    Attachment { attachment: Attachment, source: std::io::Error },
    #[error("MCP initialize failed")]
    Initialize { source: Box<rmcp::service::ServerInitializeError> },
    #[error("MCP stdio service failed")]
    Serve { source: tokio::task::JoinError },
    #[cfg(feature = "routing")]
    #[error(transparent)]
    Router(#[from] crate::routing::RouterError),
}

#[cfg(feature = "stdio")]
impl From<StdioError> for sysexits::ExitCode {
    fn from(value: StdioError) -> Self {
        match value {
            StdioError::Attachment { source, .. } => source.into(),
            StdioError::Initialize { .. } => Self::Protocol,
            StdioError::Serve { .. } => Self::Software,
            #[cfg(feature = "routing")]
            StdioError::Router(_) => Self::Software,
        }
    }
}

impl From<McpError> for ErrorData {
    fn from(value: McpError) -> Self { ToolError(value).into() }
}

impl Remedy for McpError {
    fn next(&self) -> Option<Next> {
        match self {
            Self::ResourceNotFound { .. } => Some(Next::Method(ListResourcesRequestMethod::VALUE)),
            Self::Stopping => Some(Next::Retry),
            Self::Task { .. } => None,
            #[cfg(feature = "routing")]
            Self::Router(error) => error.next(),
        }
    }

    fn code(&self) -> ErrorCode {
        match self {
            Self::ResourceNotFound { .. } => ErrorCode::RESOURCE_NOT_FOUND,
            Self::Stopping => ErrorCode::INTERNAL_ERROR,
            Self::Task { .. } => ErrorCode::INVALID_PARAMS,
            #[cfg(feature = "routing")]
            Self::Router(error) => error.code(),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn fail(error: impl Error) -> ErrorData { ErrorData::internal_error(Report::new(error).to_string(), None) }

#[must_use]
pub fn refuse(error: ServiceError) -> ErrorData {
    match error {
        ServiceError::McpError(data) => data,
        other => fail(other),
    }
}
