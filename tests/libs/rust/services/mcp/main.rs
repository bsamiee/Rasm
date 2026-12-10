#![feature(default_field_values, error_reporter)]

use std::io;

use rasm_mcp::{McpError, RouterError};
use rasm_testing::Scope;
use rmcp::ErrorData;
use tokio::sync::AcquireError;
use tokio::time::error::Elapsed;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Mcp(#[from] McpError),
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
    #[error("missing expected {0}")]
    Missing(&'static str),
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
