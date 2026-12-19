use core::assert_matches;
use core::cell::Cell;
use core::future::ready;
use core::panic::Location;
use core::sync::atomic::{AtomicUsize, Ordering};
use core::time::Duration;
use std::sync::Arc;

use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use rasm_mcp::Hub;
use rasm_mcp::hub::resync;
use rasm_mcp::routing::resources::ResourceRouter;
use rasm_mcp::routing::{Routers, Server, Settings};
use reqwest::StatusCode;
use reqwest::header::{ACCEPT, ORIGIN};
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, ClientCapabilities, ClientRequest, CreateTaskResult, EmptyResult, ErrorCode, GetTaskParams, GetTaskRequest, Implementation, InitializeRequest,
    InitializeRequestParams, JsonObject, JsonRpcRequest, PingRequest, ProtocolVersion, Request, RequestId, Resource, ServerNotification, SubscribeRequestParams, SubscriptionFilter,
    UnsubscribeRequestParams,
};
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::{tool, tool_router};
use rstest::rstest;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::errors::Failure;
use crate::http::endpoint;
use crate::protocol::Client;

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone, Default)]
struct SharedApp(CancellationToken);

impl Server for SharedApp {}

#[tool_router]
impl SharedApp {
    #[tool(description = "Blocks until slow_gate notifies")]
    async fn slow(&self) -> String {
        self.0.cancelled().await;
        "finished".to_owned()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::none(json!({}), &[], vec![])]
#[case::tools_and_uris(json!({"toolsListChanged":true,"promptsListChanged":false,"resourcesListChanged":false}), &["a://1", "a://2"], vec![
    json!({"method":"notifications/tools/list_changed"}),
    json!({"method":"notifications/resources/updated","params":{"uri":"a://1"}}),
    json!({"method":"notifications/resources/updated","params":{"uri":"a://2"}}),
])]
#[case::all_flags_and_one_uri(json!({"toolsListChanged":true,"promptsListChanged":true,"resourcesListChanged":true}), &["a://1"], vec![
    json!({"method":"notifications/tools/list_changed"}),
    json!({"method":"notifications/prompts/list_changed"}),
    json!({"method":"notifications/resources/list_changed"}),
    json!({"method":"notifications/resources/updated","params":{"uri":"a://1"}}),
])]
fn resync_emits_only_enabled_list_notifications_and_every_uri(#[case] filter: Value, #[case] uris: &[&str], #[case] expected: Vec<Value>) -> Result<(), Failure> {
    let filter: SubscriptionFilter = serde_path_to_error::deserialize(filter)?;
    let actual = resync(&filter, uris.iter().map(|&uri| uri.to_owned())).map(serde_json::to_value).process_results(|notifications| notifications.counts())?;
    assert_eq!(actual, expected.into_iter().counts(), "{filter:?}, {uris:?}");
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn shared_subscriptions_deduplicate_tasks_lag_triggers_resync_and_drain_rejects_new_calls() -> Result<(), Failure> {
    let sub_starts = Arc::new(AtomicUsize::new(0));
    let starts = sub_starts.clone();
    let app = SharedApp::default();
    let uri = "shared://item";
    let resources = ResourceRouter::default().resource(
        Resource::new(uri, "Item"),
        |_| ready("v".to_owned()),
        move |_| {
            starts.fetch_add(1, Ordering::SeqCst);
            stream::pending()
        },
    );
    let captured = Cell::new(None);
    let hub = Hub::routed(Implementation::new("shared", "1.0.0"), Settings { task_after: Some(Duration::ZERO), .. }, async |routers: Routers<SharedApp>| {
        routers.tools(SharedApp::tool_router())?;
        routers.resources(resources)?;
        captured.set(Some(routers));
        Ok(app.clone())
    })
    .await?;
    let routers = captured.into_inner().ok_or(Location::caller())?;

    let (mut first, mut second) = (Client::opened(&hub).await?, Client::opened(&hub).await?);
    let subscribe = ClientRequest::SubscribeRequest(Request::new(SubscribeRequestParams::new(uri)));
    first.asked::<EmptyResult>(1, subscribe.clone()).await?;
    second.asked::<EmptyResult>(1, subscribe).await?;
    assert_eq!(sub_starts.load(Ordering::SeqCst), 1, "two subscribers share one subscription task");
    second.asked::<EmptyResult>(2, ClientRequest::UnsubscribeRequest(Request::new(UnsubscribeRequestParams::new(uri)))).await?;

    (0..80).for_each(|_| routers.notify_resource_list_changed());
    let saw_resync_uri =
        first.messages().take(10).try_any(|message| ready(matches!(message.into_notification(), Some(ServerNotification::ResourceUpdatedNotification(updated)) if updated.params.uri == uri))).await?;
    assert!(saw_resync_uri, "lagged broadcast triggers resync for subscribed URI");

    let task_caps = ClientCapabilities::builder().enable_tasks().build();
    let (mut task_client, mut other_client) = (Client::opened_with(&hub, task_caps.clone()).await?, Client::opened_with(&hub, task_caps).await?);
    let created: CreateTaskResult = task_client.asked(10, CallToolRequest::new(CallToolRequestParams::new("slow").with_arguments(JsonObject::new()))).await?;
    let stolen = other_client.answer(11, GetTaskRequest::new(GetTaskParams::new(created.task.task_id))).await?;
    assert_matches!(stolen, Err(error) if error.code == ErrorCode::INVALID_PARAMS && error.data.as_ref().is_some_and(|data| data["_tag"] == "Task"), "other connection cannot read task");

    app.0.cancel();
    hub.drain().await;
    let after_drain = task_client.answer(12, PingRequest::default()).await?;
    assert_matches!(after_drain, Err(error) if error.code == ErrorCode::INTERNAL_ERROR && error.data.as_ref().is_some_and(|data| data["_tag"] == "Stopping"), "requests after drain are refused");
    assert_matches!(tokio::join!(first.close(), second.close(), task_client.close(), other_client.close()), (Ok(()), Ok(()), Ok(()), Ok(())), "all peers close cleanly");
    Ok(())
}

#[tokio::test]
async fn hub_http_enforces_bound_origin_allowlist() -> Result<(), Failure> {
    let hub = Hub::routed(Implementation::new("http", "1.0.0"), Settings { .. }, async |_| Ok(SharedApp::default())).await?;
    let config = StreamableHttpServerConfig::default().with_allowed_hosts(vec!["localhost".to_owned()]);
    endpoint(&hub, config, async |address| {
        let client = reqwest::Client::builder().no_proxy().build()?;
        let bound_origin = format!("http://{address}");
        let url = format!("{bound_origin}/mcp");
        let params = InitializeRequestParams::new(ClientCapabilities::default(), Implementation::new("origin-client", "1")).with_protocol_version(ProtocolVersion::LATEST_WITH_INITIALIZE);
        let initialize = JsonRpcRequest::new(RequestId::Number(1), InitializeRequest::new(params));
        let sent = |origin: &str| client.post(&url).header(ORIGIN, origin).header(ACCEPT, "application/json, text/event-stream").json(&initialize).send();
        let allowed = sent(&bound_origin).await?;
        assert_eq!(allowed.status(), StatusCode::OK, "bound origin allowed: {allowed:?}");
        let rejected = sent("http://elsewhere.example").await?;
        assert_eq!(rejected.status(), StatusCode::FORBIDDEN, "foreign origin rejected with 403: {rejected:?}");
        Ok(())
    })
    .await
}
