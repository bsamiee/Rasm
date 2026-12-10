use core::future::ready;
use std::sync::Arc;

use futures::stream;
use rasm_mcp::{Hub, McpError, ResourceRouter, Router, Routers, Server, Settings};
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{Implementation, Resource};
use rmcp::{ServiceExt as _, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;

use crate::Outcome;

// --- [CONSTANTS] ------------------------------------------------------------------------

pub(crate) const ASSET_URI: &str = "bench://asset/text";

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Debug, Deserialize, JsonSchema)]
struct Echo {
    text: String,
}

#[derive(Debug, Clone)]
pub(crate) struct Asset {
    payload: Arc<str>,
    tag: Option<Arc<str>>,
}

impl Server for Asset {}

#[tool_router]
impl Asset {
    #[tool(description = "Return the synthetic text with the upstream identity, if assigned")]
    fn echo(&self, Parameters(Echo { text }): Parameters<Echo>) -> String {
        match &self.tag {
            Some(tag) => format!("{tag}:{text}"),
            None => text,
        }
    }
}

// --- [OPERATIONS] -----------------------------------------------------------------------

pub(crate) async fn hub(payload: Arc<str>, tag: Option<Arc<str>>) -> Result<Arc<Hub<Router<Asset>>>, McpError> {
    Hub::routed(Implementation::new("bench-asset", "1"), Settings { .. }, async |routers: Routers<Asset>| {
        routers.tools(Asset::tool_router())?;
        routers.resources(ResourceRouter::default().resource(
            Resource::new(ASSET_URI, "Synthetic asset").with_mime_type("text/plain"),
            |asset: Asset| ready(asset.payload.to_string()),
            |_| stream::pending(),
        ))?;
        Ok(Asset { payload, tag })
    })
    .await
}

pub async fn serve_echo(tag: String) -> Outcome<()> {
    let hub = hub(Arc::from(""), Some(Arc::from(tag))).await?;
    let running = hub.connection().serve(rmcp::transport::stdio()).await?;
    running.waiting().await?;
    hub.drain().await;
    Ok(())
}
