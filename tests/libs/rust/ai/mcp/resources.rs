use core::assert_matches;
use core::future::ready;
use core::panic::Location;
use std::sync::Arc;

use bytes::Bytes;
use futures::stream;
use rasm_mcp::routing::resources::ResourceRouter;
use rasm_mcp::routing::{DeclarationError, Router, RouterError, Server, Settings};
use rasm_mcp::{Hub, McpError};
use rmcp::Json;
use rmcp::model::{ErrorCode, Implementation, ReadResourceRequest, ReadResourceRequestParams, ReadResourceResult, Resource, ResourceContents, ResourceTemplate};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::errors::Failure;
use crate::protocol::Client;

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, Deserialize, Serialize)]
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

#[derive(Debug, Clone)]
struct ResourceApp;

impl Server for ResourceApp {}

async fn resource_hub(router: ResourceRouter<ResourceApp>) -> Result<Arc<Hub<Router<ResourceApp>>>, McpError> {
    Hub::routed(Implementation::new("resources", "1.0.0"), Settings { .. }, async |routers| {
        routers.resources(router)?;
        Ok(ResourceApp)
    })
    .await
}

// --- [TESTS] ---------------------------------------------------------------------------

#[tokio::test(start_paused = true)]
async fn resource_templates_route_rfc6570_queries_literals_and_reject_bad_encoding_or_types() -> Result<(), Failure> {
    let router = ResourceRouter::default()
        .resource(Resource::new("app://blob", "Binary"), |_| ready(Bytes::from_static(b"abc")), |_| stream::pending())
        .template(
            ResourceTemplate::new("app://items{/id}/file{.ext}?kind=wall{&limit}", "Item"),
            |_, params: ItemParams| ready(Json(params)),
            |_, _: ItemParams| stream::pending(),
            |_, _, _| ready(Ok::<_, rmcp::ErrorData>(Vec::new())),
        )
        .template(
            ResourceTemplate::new("app://files/{+rest}", "File"),
            |_, TailParams { rest }: TailParams| ready(rest),
            |_, _: TailParams| stream::pending(),
            |_, _, _| ready(Ok::<_, rmcp::ErrorData>(Vec::new())),
        );
    let hub = resource_hub(router).await?;
    let mut client = Client::opened(&hub).await?;
    let read = |uri: &str| ReadResourceRequest::new(ReadResourceRequestParams::new(uri));

    let blob: ReadResourceResult = client.asked(1, read("app://blob")).await?;
    assert_matches!(blob.contents.as_slice(), [ResourceContents::BlobResourceContents { blob, .. }] if blob == "YWJj", "Bytes base64 encoded");

    let item: ReadResourceResult = client.asked(2, read("app://items/42/file.json?kind=wall&limit=10")).await?;
    let parsed: Value = match &item.contents {
        deref!([ResourceContents::TextResourceContents { text, .. }]) => Ok(text),
        _ => Err(Location::caller()),
    }?
    .parse()?;
    assert_eq!(parsed, json!({ "id": 42, "ext": "json", "limit": 10 }), "path, dot, and query variables decoded");

    let wrong_literal = client.answer(3, read("app://items/42/file.json?kind=door&limit=10")).await?;
    assert_matches!(wrong_literal, Err(error) if error.code == ErrorCode::RESOURCE_NOT_FOUND, "mismatched literal query yields ResourceNotFound");

    let tail: ReadResourceResult = client.asked(4, read("app://files/a/b/c.txt")).await?;
    assert_matches!(tail.contents.as_slice(), [ResourceContents::TextResourceContents { text, .. }] if text == "a/b/c.txt", "final {{+rest}} matches multi-segment path");

    let bad_utf8 = client.answer(5, read("app://files/%FF")).await?;
    assert_matches!(bad_utf8, Err(error) if error.code == ErrorCode::INVALID_PARAMS && error.data.as_ref().is_some_and(|data| data["_tag"] == "Encoding"), "invalid UTF-8");

    let bad_type = client.answer(6, read("app://items/not_a_number/file.json?kind=wall")).await?;
    assert_matches!(bad_type, Err(error) if error.code == ErrorCode::INVALID_PARAMS && error.data.as_ref().is_some_and(|data| data["_tag"] == "Variables"), "non-integer id yields Variables");
    client.close().await
}

#[tokio::test]
async fn duplicate_static_resource_uri_is_refused_as_route_conflict() {
    let router = ResourceRouter::default().resource(Resource::new("app://same", "A"), |_| ready("a".to_owned()), |_| stream::pending()).resource(
        Resource::new("app://same", "B"),
        |_| ready("b".to_owned()),
        |_| stream::pending(),
    );
    let outcome = resource_hub(router).await;
    assert_matches!(
        outcome,
        Err(McpError::Router(RouterError::Declarations { errors })) if errors.iter().any(|err| matches!(err, DeclarationError::Route { .. })),
        "duplicate URI reported as Route conflict",
    );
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
    let router = ResourceRouter::default().template(
        ResourceTemplate::new(template, "Bad"),
        |_, _: Value| ready(String::new()),
        |_, _: Value| stream::pending(),
        |_, _, _| ready(Ok::<_, rmcp::ErrorData>(Vec::new())),
    );
    let outcome = resource_hub(router).await;
    assert_matches!(
        outcome,
        Err(McpError::Router(RouterError::Declarations { errors }))
            if errors.iter().any(|err| matches!(err, DeclarationError::Template { expression, .. } if expression == bad_expr)),
        "template {template} refused for {bad_expr}",
    );
}
