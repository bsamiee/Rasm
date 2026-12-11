use core::assert_matches;
use std::sync::Arc;

use rasm_mcp::{DeclarationError, Hub, McpError, RouterError, Routers, Server, Settings};
use rmcp::handler::server::router::tool::ToolRouter;
use rmcp::handler::server::tool::ToolRoute;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{CallToolResult, ContentBlock, Implementation, Tool};
use rmcp::{tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::json;

use crate::protocol::Client;
use crate::{Failure, Missing};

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

#[tokio::test(start_paused = true)]
async fn discriminated_union_flattening_and_violations_rank_nearest_and_excluded_keys() -> Result<(), Failure> {
    let hub = Hub::routed(Implementation::new("schemas", "1.0.0"), Settings { .. }, async |routers: Routers<SchemaApp>| {
        routers.tools(SchemaApp::tool_router())?;
        Ok(SchemaApp)
    })
    .await?;
    let mut client = Client::opened(&hub).await?;

    let listed = client.asked(1, "tools/list", json!({})).await?;
    let tools = listed["result"]["tools"].as_array().ok_or(Failure::Missing(Missing::ToolsArray))?;
    let act_tool = tools.iter().find(|tool| tool["name"] == "act").ok_or(Failure::Missing(Missing::ActTool))?;
    assert!(act_tool["inputSchema"]["properties"]["mode"]["oneOf"].is_array(), "discriminated tag flattened into oneOf");
    assert!(act_tool["inputSchema"]["properties"]["content"]["description"].as_str().is_some_and(|desc| desc.contains("write")), "branch-scoped parameter documents owning tag");

    let tree_tool = tools.iter().find(|tool| tool["name"] == "tree").ok_or(Failure::Missing(Missing::TreeTool))?;
    assert!(tree_tool["inputSchema"]["$defs"].is_object(), "circular $defs preserved when dereference fails");

    let valid = client.asked(2, "tools/call", json!({ "name": "act", "arguments": { "mode": "read", "path": "a.txt" } })).await?;
    assert_eq!(valid["result"]["content"][0]["text"], "read:a.txt", "valid branch call succeeds");

    let excluded = client.asked(3, "tools/call", json!({ "name": "act", "arguments": { "mode": "read", "path": "a.txt", "content": "nope" } })).await?;
    assert_eq!(excluded["result"]["isError"], true, "excluded parameter returns tool error");
    let excluded_text = excluded["result"]["content"][0]["text"].as_str().ok_or(Failure::Missing(Missing::ExcludedText))?;
    assert!(excluded_text.contains("taken with other arguments only"), "branch-excluded parameter explained: {excluded_text}");

    let typo = client.asked(4, "tools/call", json!({ "name": "act", "arguments": { "mode": "read", "path": "a.txt", "ptha": "extra" } })).await?;
    assert_eq!(typo["result"]["isError"], true, "unknown parameter returns tool error");
    let typo_text = typo["result"]["content"][0]["text"].as_str().ok_or(Failure::Missing(Missing::TypoText))?;
    assert!(typo_text.contains("not a parameter, nearest") && typo_text.contains("path"), "nearest parameter suggested: {typo_text}");

    let wrong_type = client.asked(5, "tools/call", json!({ "name": "act", "arguments": { "mode": "read", "path": 123 } })).await?;
    assert_eq!(wrong_type["result"]["isError"], true, "type mismatch returns tool error");

    let missing_tool = client.asked(6, "tools/call", json!({ "name": "ac", "arguments": {} })).await?;
    assert_eq!(missing_tool["error"]["data"]["_tag"], "ToolNotFound", "unknown tool returns ToolNotFound");
    assert_eq!(missing_tool["error"]["data"]["nearest"][0], "act", "nearest tool name suggested");
    Ok(())
}

#[tokio::test]
async fn invalid_tool_name_is_refused_at_registration() {
    let outcome = Hub::routed(Implementation::new("invalid", "1.0.0"), Settings { .. }, async |routers: Routers<SchemaApp>| {
        let mut router = ToolRouter::<SchemaApp>::new();
        let bad = Tool::new("bad tool!", "invalid name", Arc::new(rmcp::model::object(json!({ "type": "object", "properties": {} }))));
        router.add_route(ToolRoute::new_dyn(bad, |_| Box::pin(core::future::ready(Ok(CallToolResult::success(vec![ContentBlock::text("ok")]).into())))));
        routers.tools(router)?;
        Ok(SchemaApp)
    })
    .await;
    assert_matches!(
        outcome,
        Err(McpError::Router(RouterError::Declarations { errors })) if errors.iter().any(|err| matches!(err, DeclarationError::ToolName { tool } if tool == "bad tool!")),
        "invalid tool name refused with ToolName",
    );
}
