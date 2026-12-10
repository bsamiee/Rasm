use core::assert_matches;
use core::future::ready;

use bytes::Bytes;
use futures::stream;
use rasm_mcp::{DeclarationError, Hub, IntoResourceContents as _, ResourceRouter, RouterError, Routers, Server, Settings};
use rmcp::Json;
use rmcp::model::{ErrorCode, Implementation, Resource, ResourceContents, ResourceTemplate};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::Failure;
use crate::protocol::Client;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct ResourceApp;

impl Server for ResourceApp {}

#[derive(Debug, Deserialize)]
struct ItemParams {
    id: u32,
    #[serde(default)]
    ext: Option<String>,
    #[serde(default)]
    limit: Option<u32>,
}

#[derive(Debug, Deserialize)]
struct TailParams {
    rest: String,
}

#[derive(Debug, Serialize)]
struct Payload {
    id: u32,
    ext: Option<String>,
    limit: Option<u32>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test(start_paused = true)]
async fn resource_templates_route_rfc6570_queries_literals_and_reject_bad_encoding_or_types() -> Result<(), Failure> {
    let router = ResourceRouter::default()
        .resource(Resource::new("app://blob", "Binary"), |_| ready(Bytes::from_static(b"abc")), |_| stream::pending())
        .template(
            ResourceTemplate::new("app://items{/id}/file{.ext}?kind=wall{&limit}", "Item"),
            |_, params: ItemParams| ready(Json(Payload { id: params.id, ext: params.ext, limit: params.limit })),
            |_, _: ItemParams| stream::pending(),
            |_, _, _| ready(Ok::<_, rmcp::ErrorData>(Vec::new())),
        )
        .template(
            ResourceTemplate::new("app://files/{+rest}", "File"),
            |_, TailParams { rest }: TailParams| ready(rest),
            |_, _: TailParams| stream::pending(),
            |_, _, _| ready(Ok::<_, rmcp::ErrorData>(Vec::new())),
        );
    let hub = Hub::routed(Implementation::new("res", "1.0.0"), Settings { .. }, async |routers: Routers<ResourceApp>| {
        routers.resources(router)?;
        Ok(ResourceApp)
    })
    .await?;
    let mut client = Client::opened(&hub).await?;

    let blob = client.asked(1, "resources/read", json!({ "uri": "app://blob" })).await?;
    assert_eq!(blob["result"]["contents"][0]["blob"], "YWJj", "Bytes base64 encoded");

    let item = client.asked(2, "resources/read", json!({ "uri": "app://items/42/file.json?kind=wall&limit=10" })).await?;
    let parsed: serde_json::Value = item["result"]["contents"][0]["text"].as_str().ok_or(Failure::Missing("json text"))?.parse()?;
    assert_eq!(parsed, json!({ "id": 42, "ext": "json", "limit": 10 }), "path, dot, and query variables decoded");

    let wrong_literal = client.asked(3, "resources/read", json!({ "uri": "app://items/42/file.json?kind=door&limit=10" })).await?;
    assert_eq!(wrong_literal["error"]["code"], json!(ErrorCode::RESOURCE_NOT_FOUND.0), "mismatched literal query yields ResourceNotFound");

    let tail = client.asked(4, "resources/read", json!({ "uri": "app://files/a/b/c.txt" })).await?;
    assert_eq!(tail["result"]["contents"][0]["text"], "a/b/c.txt", "final {{+rest}} matches multi-segment path");

    let bad_utf8 = client.asked(5, "resources/read", json!({ "uri": "app://files/%FF" })).await?;
    assert_eq!(bad_utf8["error"]["code"], json!(ErrorCode::INVALID_PARAMS.0), "invalid UTF-8 percent encoding refused");
    assert_eq!(bad_utf8["error"]["data"]["_tag"], "Encoding", "error tag names Encoding");

    let bad_type = client.asked(6, "resources/read", json!({ "uri": "app://items/not_a_number/file.json?kind=wall" })).await?;
    assert_eq!(bad_type["error"]["code"], json!(ErrorCode::INVALID_PARAMS.0), "non-integer id refused");
    assert_eq!(bad_type["error"]["data"]["_tag"], "Variables", "error tag names Variables");
    Ok(())
}

#[rstest]
#[case::fragment("app://doc{#frag}", "#frag")]
#[case::semicolon("app://doc{;param}", ";param")]
#[case::explode("app://doc/{x*}", "x*")]
#[case::prefix(concat!("app://doc/{x", ":3}"), "x:3")]
#[case::non_final_reserved("app://doc/{+mid}/tail", "+mid")]
#[case::unclosed("app://doc/{open", "open")]
#[tokio::test]
async fn unsupported_rfc6570_templates_are_refused_at_registration(#[case] template: &str, #[case] bad_expr: &str) {
    let outcome = Hub::routed(Implementation::new("bad", "1.0.0"), Settings { .. }, async |routers: Routers<ResourceApp>| {
        let router = ResourceRouter::default().template(
            ResourceTemplate::new(template, "Bad"),
            |_, _: serde_json::Value| ready(String::new()),
            |_, _: serde_json::Value| stream::pending(),
            |_, _, _| ready(Ok::<_, rmcp::ErrorData>(Vec::new())),
        );
        routers.resources(router)?;
        Ok(ResourceApp)
    })
    .await;
    assert_matches!(
        outcome,
        Err(rasm_mcp::McpError::Router(RouterError::Declarations { errors }))
            if errors.iter().any(|err| matches!(err, DeclarationError::Template { expression, .. } if expression == bad_expr)),
        "template {template} refused for {bad_expr}",
    );
}

#[tokio::test]
async fn duplicate_static_resource_uri_is_refused_as_route_conflict() {
    let outcome = Hub::routed(Implementation::new("dup", "1.0.0"), Settings { .. }, async |routers: Routers<ResourceApp>| {
        let router = ResourceRouter::default()
            .resource(Resource::new("app://same", "A"), |_| ready("a".to_owned()), |_| stream::pending())
            .resource(Resource::new("app://same", "B"), |_| ready("b".to_owned()), |_| stream::pending());
        routers.resources(router)?;
        Ok(ResourceApp)
    })
    .await;
    assert_matches!(
        outcome,
        Err(rasm_mcp::McpError::Router(RouterError::Declarations { errors })) if errors.iter().any(|err| matches!(err, DeclarationError::Route { .. })),
        "duplicate URI reported as Route conflict",
    );
}

#[test]
fn into_resource_contents_handles_vec_and_result() -> Result<(), Failure> {
    let direct = vec![ResourceContents::text("hi", "app://x")].into_resource_contents("app://x".to_owned(), None)?;
    assert_eq!(direct.len(), 1, "Vec<ResourceContents> passes through");
    let ok_val = Ok::<_, rmcp::ErrorData>("hello".to_owned()).into_resource_contents("app://y".to_owned(), Some("text/plain".to_owned()))?;
    assert_eq!(ok_val.len(), 1, "Result<String> wraps text content");
    Ok(())
}
