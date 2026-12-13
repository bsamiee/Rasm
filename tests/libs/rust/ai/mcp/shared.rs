use core::future::ready;
use core::sync::atomic::{AtomicUsize, Ordering};
use core::time::Duration;
use std::sync::{Arc, OnceLock};

use futures::{StreamExt as _, TryStreamExt as _, stream};
use rasm_mcp::{Hub, ResourceRouter, Routers, Server, Settings, resync};
use rmcp::model::{ClientCapabilities, ErrorCode, Implementation, Resource, SubscriptionFilter};
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::{tool, tool_router};
use rstest::rstest;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Notify, watch};
use tokio_stream::wrappers::WatchStream;
use tokio_util::task::AbortOnDropHandle;

use crate::protocol::Client;
use crate::{Failure, Missing};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct SharedApp {
    sub_starts: Arc<AtomicUsize>,
    watched: watch::Sender<u64>,
    slow_gate: Arc<Notify>,
    routers: Routers<Self>,
}

impl Server for SharedApp {}

#[tool_router]
impl SharedApp {
    #[tool(description = "Blocks until slow_gate notifies")]
    async fn slow(&self) -> String {
        self.slow_gate.notified().await;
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
    let filter: SubscriptionFilter = serde_path_to_error::deserialize(filter).map_err(serde_path_to_error::Error::into_inner)?;
    let actual = resync(&filter, uris.iter().map(|&uri| uri.to_owned())).map(serde_json::to_value).try_collect::<Vec<_>>()?;
    let ordered = |values: Vec<Value>| Vec::from_iter(itertools::Itertools::sorted_by_cached_key(values.into_iter(), Value::to_string));
    assert_eq!(ordered(actual), ordered(expected), "{filter:?}, {uris:?}");
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn shared_subscriptions_deduplicate_tasks_lag_triggers_resync_and_drain_rejects_new_calls() -> Result<(), Failure> {
    let sub_starts = Arc::new(AtomicUsize::new(0));
    let watched = watch::Sender::new(0_u64);
    let slow_gate = Arc::new(Notify::new());
    let captured = OnceLock::new();
    let hub = Hub::routed(Implementation::new("shared", "1.0.0"), Settings { task_after: Some(Duration::ZERO), .. }, async |routers: Routers<SharedApp>| {
        let resources = ResourceRouter::default().resource(
            Resource::new("shared://item", "Item"),
            |_| ready("v".to_owned()),
            |app: SharedApp| {
                app.sub_starts.fetch_add(1, Ordering::SeqCst);
                WatchStream::from_changes(app.watched.subscribe()).map(drop)
            },
        );
        routers.tools(SharedApp::tool_router())?;
        routers.resources(resources)?;
        let app = SharedApp { sub_starts: Arc::clone(&sub_starts), watched: watched.clone(), slow_gate: Arc::clone(&slow_gate), routers };
        _ = captured.get_or_init(|| app.clone());
        Ok(app)
    })
    .await?;
    let app = captured.into_inner().ok_or(Failure::Missing(Missing::CapturedApp))?;

    let (mut first, mut second) = (Client::opened(&hub).await?, Client::opened(&hub).await?);
    assert_eq!(first.asked(1, "resources/subscribe", json!({ "uri": "shared://item" })).await?["result"], json!({}));
    assert_eq!(second.asked(1, "resources/subscribe", json!({ "uri": "shared://item" })).await?["result"], json!({}));
    assert_eq!(sub_starts.load(Ordering::SeqCst), 1, "two subscribers share one subscription task");
    assert_eq!(second.asked(2, "resources/unsubscribe", json!({ "uri": "shared://item" })).await?["result"], json!({}));

    (0..80).for_each(|_| app.routers.notify_resource_list_changed());
    let saw_resync_uri = stream::unfold(&mut first, async |client| Some((client.next().await, client)))
        .take(10)
        .try_any(|msg| ready(msg["method"] == "notifications/resources/updated" && msg["params"]["uri"] == "shared://item"))
        .await?;
    assert!(saw_resync_uri, "lagged broadcast triggers resync for subscribed URI");

    let task_caps = serde_json::to_value(ClientCapabilities::builder().enable_tasks().build())?;
    let mut task_client = Client::opened_with(&hub, task_caps.clone()).await?;
    let mut other_client = Client::opened_with(&hub, task_caps).await?;
    let created = task_client.asked(10, "tools/call", json!({ "name": "slow", "arguments": {} })).await?;
    assert_eq!(created["result"]["resultType"], "task", "slow call materializes an async task");
    let task_id = created["result"]["taskId"].as_str().ok_or(Failure::Missing(Missing::TaskId))?.to_owned();
    let stolen = other_client.asked(11, "tasks/get", json!({ "taskId": task_id })).await?;
    assert_eq!(stolen["error"]["code"], json!(ErrorCode::INVALID_PARAMS.0), "other connection cannot read task");
    assert_eq!(stolen["error"]["data"]["_tag"], "Task", "error tag names Task ownership violation");

    slow_gate.notify_waiters();
    hub.drain().await;
    let after_drain = task_client.asked(12, "ping", json!({})).await?;
    assert_eq!(after_drain["error"]["code"], json!(ErrorCode::INTERNAL_ERROR.0), "requests after drain are refused");
    assert_eq!(after_drain["error"]["data"]["_tag"], "Stopping", "error tag names Stopping");
    Ok(())
}

#[tokio::test]
async fn hub_http_enforces_bound_origin_allowlist() -> Result<(), Failure> {
    let hub = Hub::routed(Implementation::new("http", "1.0.0"), Settings { .. }, async |routers: Routers<SharedApp>| {
        Ok(SharedApp { sub_starts: Arc::new(AtomicUsize::new(0)), watched: watch::Sender::new(0), slow_gate: Arc::new(Notify::new()), routers })
    })
    .await?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let address = listener.local_addr()?;
    let service = hub.http(address, LocalSessionManager::default().into(), StreamableHttpServerConfig::default().with_allowed_hosts(vec!["localhost".to_owned()]));
    let _serving = AbortOnDropHandle::new(tokio::spawn(axum::serve(listener, axum::Router::new().nest_service("/mcp", service)).into_future()));

    let send_raw = async |origin: &str| -> Result<String, Failure> {
        let mut stream = TcpStream::connect(address).await?;
        let body = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#;
        let request = format!(
            "POST /mcp HTTP/1.1\r\nHost: {address}\r\nOrigin: {origin}\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\n\
            Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len(),
        );
        stream.write_all(request.as_bytes()).await?;
        let mut response = String::new();
        assert!(stream.read_to_string(&mut response).await? > 0, "http server wrote response");
        Ok(response)
    };

    let allowed = send_raw(&format!("http://{address}")).await?;
    assert!(allowed.starts_with("HTTP/1.1 200 "), "bound origin allowed: {allowed}");
    let rejected = send_raw("http://evil.example").await?;
    assert!(rejected.starts_with("HTTP/1.1 403 "), "foreign origin rejected with 403: {rejected}");
    Ok(())
}
