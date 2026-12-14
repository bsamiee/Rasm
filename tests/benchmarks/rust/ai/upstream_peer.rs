#![feature(default_field_values, error_reporter)]

use std::error::Report;
use std::sync::Arc;

use clap::Parser;
use rasm_mcp::{Hub, McpError, Routers, Server, Settings};
use rmcp::handler::server::wrapper::Parameters;
use rmcp::service::ServerInitializeError;
use rmcp::{ServiceExt as _, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use tokio::task::JoinError;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Parser)]
struct Arguments {
    tag: Arc<str>,
}

#[derive(Deserialize, JsonSchema)]
struct Echo {
    text: String,
}

#[derive(Debug, Clone)]
struct Upstream {
    tag: Arc<str>,
}

impl Server for Upstream {}

#[tool_router]
impl Upstream {
    #[tool(description = "Return the text prefixed with this upstream's tag")]
    fn echo(&self, Parameters(Echo { text }): Parameters<Echo>) -> String { format!("{}:{text}", self.tag) }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Route(#[from] McpError),
    #[error(transparent)]
    Initialize(#[from] Box<ServerInitializeError>),
    #[error(transparent)]
    Join(#[from] JoinError),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Report<Failure>> {
    let Arguments { tag } = Arguments::parse();
    let hub = Hub::routed(rasm_mcp::implementation!(), Settings { .. }, async |routers: Routers<Upstream>| {
        routers.tools(Upstream::tool_router())?;
        Ok::<_, McpError>(Upstream { tag })
    })
    .await
    .map_err(Failure::from)?;
    Box::pin(hub.connection().serve(rmcp::transport::stdio())).await.map_err(Box::new).map_err(Failure::from)?.waiting().await.map_err(Failure::from)?;
    hub.drain().await;
    Ok(())
}
