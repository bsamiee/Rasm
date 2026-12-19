use core::assert_matches;
use core::panic::Location;
use std::sync::Arc;

use rasm_mcp::routing::{DeclarationError, Router, RouterError, Server, Settings};
use rasm_mcp::{Hub, McpError};
use rmcp::handler::server::router::tool::ToolRouter;
use rmcp::handler::server::tool::ToolRoute;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{CallToolRequest, CallToolRequestParams, CallToolResult, ContentBlock, Implementation, JsonObject, Tool, object};
use rmcp::{tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::json;

use crate::errors::Failure;
use crate::protocol::Client;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct SchemaApp;

impl Server for SchemaApp {}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(tag = "mode", rename_all = "snake_case")]
enum Action {
    Read { path: String },
    Write { path: String, content: String },
}

#[derive(Debug, Deserialize, JsonSchema)]
struct ActParams {
    #[serde(flatten)]
    action: Action,
}

#[derive(Debug, Deserialize, JsonSchema)]
struct TreeNode {
    label: String,
    child: Option<Box<Self>>,
}

#[tool_router]
impl SchemaApp {
    #[tool(description = "Discriminated union tool")]
    fn act(Parameters(ActParams { action }): Parameters<ActParams>) -> String {
        match action {
            Action::Read { path } => format!("read:{path}"),
            Action::Write { path, content } => format!("write:{path}:{content}"),
        }
    }

    #[tool(description = "Recursive schema tool")]
    fn tree(Parameters(node): Parameters<TreeNode>) -> String {
        match node.child {
            Some(child) => format!("{}/{}", node.label, child.label),
            None => node.label,
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn schema_hub(router: ToolRouter<SchemaApp>) -> Result<Arc<Hub<Router<SchemaApp>>>, McpError> {
    Hub::routed(Implementation::new("schemas", "1.0.0"), Settings { .. }, async |routers| {
        routers.tools(router)?;
        Ok(SchemaApp)
    })
    .await
}

#[tokio::test(start_paused = true)]
async fn discriminated_union_flattening_and_violations_rank_nearest_and_excluded_keys() -> Result<(), Failure> {
    let hub = schema_hub(SchemaApp::tool_router()).await?;
    let mut client = Client::opened(&hub).await?;

    let tools = client.tools(1, None).await?.tools;
    let schema = |name| tools.iter().find(|tool| tool.name == name).map(|tool| &tool.input_schema).ok_or(Location::caller());
    let properties = &schema("act")?["properties"];
    assert!(properties["mode"]["oneOf"].is_array(), "discriminated tag flattened into oneOf");
    assert!(properties["content"]["description"].as_str().is_some_and(|desc| desc.contains("write")), "branch-scoped parameter documents owning tag");
    assert!(schema("tree")?["$defs"].is_object(), "circular $defs preserved when dereference fails");

    let mut act = async |id, arguments| client.asked::<CallToolResult>(id, CallToolRequest::new(CallToolRequestParams::new("act").with_arguments(object(arguments)))).await;
    let valid = act(2, json!({ "mode": "read", "path": "a.txt" })).await?;
    assert_ne!(valid.is_error, Some(true), "valid branch call succeeds");
    assert_matches!(valid.content.as_slice(), [ContentBlock::Text(content)] if content.text == "read:a.txt");

    let excluded = act(3, json!({ "mode": "read", "path": "a.txt", "content": "nope" })).await?;
    assert_eq!(excluded.is_error, Some(true), "excluded parameter returns tool error");
    assert_matches!(excluded.content.as_slice(), [ContentBlock::Text(content)] if content.text.contains("taken with other arguments only"));

    let typo = act(4, json!({ "mode": "read", "path": "a.txt", "ptha": "extra" })).await?;
    assert_eq!(typo.is_error, Some(true), "unknown parameter returns tool error");
    assert_matches!(typo.content.as_slice(), [ContentBlock::Text(content)] if content.text.contains("not a parameter, nearest") && content.text.contains("path"));

    let wrong_type = act(5, json!({ "mode": "read", "path": 123 })).await?;
    assert_eq!(wrong_type.is_error, Some(true), "type mismatch returns tool error");

    let missing_tool = client.answer(6, CallToolRequest::new(CallToolRequestParams::new("ac").with_arguments(JsonObject::new()))).await?;
    assert_matches!(missing_tool, Err(error) if error.data.as_ref().is_some_and(|data| data["_tag"] == "ToolNotFound" && data["nearest"][0] == "act"), "nearest tool name suggested");
    client.close().await
}

#[tokio::test]
async fn invalid_tool_name_is_refused_at_registration() {
    let bad = Tool::new("bad tool!", "invalid name", Arc::new(object(json!({ "type": "object", "properties": {} }))));
    let router = ToolRouter::<SchemaApp>::new().with_route(ToolRoute::new_dyn(bad, |_| Box::pin(core::future::ready(Ok(CallToolResult::success(vec![ContentBlock::text("ok")]).into())))));
    let outcome = schema_hub(router).await;
    assert_matches!(
        outcome,
        Err(McpError::Router(RouterError::Declarations { errors })) if errors.iter().any(|err| matches!(err, DeclarationError::ToolName { tool: "bad tool!" })),
        "invalid tool name refused with ToolName",
    );
}
