#![feature(default_field_values, deref_patterns, error_reporter)]

use std::io;

use ::http::uri::InvalidUri;
use nonempty_collections::NEVec;
use rasm_mcp::McpError;
use rasm_mcp::handles::HandleError;
use rasm_mcp::http::ServeError;
use rasm_mcp::routing::RouterError;
use rmcp::ErrorData;
use rmcp::transport::async_rw::JsonRpcMessageCodecError;
use tokio::time::error::Elapsed;
use uuid::Uuid;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
enum Failure {
    Io(io::Error),
    Http(reqwest::Error),
    Json(serde_json::Error),
    Framing(JsonRpcMessageCodecError),
    Protocol(serde_path_to_error::Error<serde_json::Error>),
    Mcp(McpError),
    Handle(HandleError<Uuid>),
    Router(RouterError),
    ErrorData(ErrorData),
    Elapsed(Elapsed),
    Authority(InvalidUri),
    Serve(ServeError),
    Receive(tokio::sync::oneshot::error::RecvError),
    Signal(tokio::sync::mpsc::error::SendError<()>),
    Request(hyper_util::client::legacy::Error),
    Body(hyper::Error),
    #[display("multiple failures: {_0:?}")]
    Many(#[error(not(source))] NEVec<Self>),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static core::panic::Location<'static>),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod conformance;
mod errors;
mod everything;
mod handles;
mod http;
mod protocol;
mod report;
mod resources;
mod schemas;
mod shared;
