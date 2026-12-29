#![feature(default_field_values, error_reporter, try_blocks_heterogeneous)]

use std::error::Report;
use std::sync::Arc;

use clap::Parser;
use rasm_mcp::routing::{Routers, Server, Settings};
use rasm_mcp::{Hub, McpError};
use rmcp::handler::server::wrapper::Parameters;
use rmcp::service::{QuitReason, ServerInitializeError};
use rmcp::{ServiceExt as _, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use tokio::task::JoinError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Route(#[from] McpError),
    #[error(transparent)]
    Initialize(#[from] Box<ServerInitializeError>),
    #[error(transparent)]
    Join(#[from] JoinError),
}

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Deserialize, JsonSchema)]
struct Echo {
    text: String,
}

#[derive(Debug, Clone, Parser)]
struct Upstream {
    tag: Arc<str>,
}

#[tool_router]
impl Upstream {
    #[tool(description = "Return the text prefixed with this upstream's tag")]
    fn echo(&self, Parameters(Echo { text }): Parameters<Echo>) -> String { format!("{}:{text}", self.tag) }
}

impl Server for Upstream {}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Report<Failure>> {
    (try bikeshed Result<(), Failure> {
        let upstream = Upstream::parse();
        let hub = Hub::routed(rasm_mcp::implementation!(), Settings { .. }, async |routers: Arc<Routers<Upstream>>| {
            routers.tools(Upstream::tool_router())?;
            Ok(upstream)
        })
        .await?;
        let serving = async {
            let attached = Box::pin(hub.connection().serve(rmcp::transport::stdio())).await.map_err(Box::new)?;
            match attached.waiting().await? {
                QuitReason::JoinError(error) => Err(Failure::from(error)),
                _ => Ok(()),
            }
        }
        .await;
        hub.drain().await;
        serving?;
    })
    .map_err(Report::new)
}
