#![feature(default_field_values, deref_patterns, error_reporter)]

use std::io;

use rasm_mcp::{HandleError, McpError, RouterError};
use rasm_testing::Scope;
use rmcp::ErrorData;
use tokio::sync::AcquireError;
use tokio::time::error::Elapsed;
use uuid::Uuid;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    ToolsArray,
    ActTool,
    TreeTool,
    ExcludedText,
    TypoText,
    JsonText,
    CompleteCallToolResponse,
    CapturedRouters,
    TaskId,
    ServerResponseLine,
    CompleteToolErrorResult,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Http(#[from] reqwest::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Protocol(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Mcp(#[from] McpError),
    #[error(transparent)]
    Handle(#[from] HandleError<Uuid>),
    #[error(transparent)]
    Router(#[from] RouterError),
    #[error(transparent)]
    ErrorData(#[from] ErrorData),
    #[error(transparent)]
    Scope(#[from] Scope),
    #[error(transparent)]
    Elapsed(#[from] Elapsed),
    #[error(transparent)]
    Acquire(#[from] AcquireError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod conformance;
mod errors;
mod everything;
mod handles;
mod protocol;
mod report;
mod resources;
mod schemas;
mod shared;
