#![feature(default_field_values)]

use core::error::Error;
use std::sync::Arc;

use clap::Parser;
use rasm_mcp::{Hub, McpError, Routers, Server, Settings};
use rmcp::ServiceExt as _;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::{tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;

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
    fn echo(&self, Parameters(Echo { text }): Parameters<Echo>) -> String {
        format!("{}:{text}", self.tag)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn Error>> {
    let Arguments { tag } = Arguments::parse();
    let hub = Hub::routed(
        rasm_mcp::implementation!(),
        Settings { .. },
        async |routers: Routers<Upstream>| {
            routers.tools(Upstream::tool_router())?;
            Ok::<_, McpError>(Upstream { tag })
        },
    )
    .await?;
    Box::pin(hub.connection().serve(rmcp::transport::stdio()))
        .await?
        .waiting()
        .await?;
    hub.drain().await;
    Ok(())
}
