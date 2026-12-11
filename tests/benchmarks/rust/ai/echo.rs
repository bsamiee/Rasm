#![feature(default_field_values)]

use std::sync::Arc;

use clap::Parser;
use rasm_bench::must;
use rasm_mcp::McpError;
use rmcp::ServiceExt as _;
use rmcp::service::ServerInitializeError;
use tokio::task::JoinError;

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Debug, Parser)]
struct Options {
    tag: String,
}

// --- [ERRORS] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum EchoError {
    #[error(transparent)]
    Mcp(#[from] McpError),
    #[error(transparent)]
    Initialize(#[from] Box<ServerInitializeError>),
    #[error(transparent)]
    Join(#[from] JoinError),
}

// --- [OPERATIONS] -----------------------------------------------------------------------

async fn serve(tag: String) -> Result<(), EchoError> {
    let hub = server::hub(Arc::from(""), Some(Arc::from(tag))).await?;
    let running = Box::pin(hub.connection().serve(rmcp::transport::stdio())).await.map_err(Box::new)?;
    running.waiting().await?;
    hub.drain().await;
    Ok(())
}

// --- [COMPOSITION] ----------------------------------------------------------------------

mod server;

#[tokio::main(flavor = "current_thread")]
async fn main() { must(serve(Options::parse().tag).await); }
