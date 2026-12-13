use core::num::NonZero;
use core::time::Duration;
use core::{assert_matches, iter};
use std::sync::Arc;

use futures::{StreamExt as _, TryStreamExt as _, stream};
use rasm_mcp::{Hub, HubService, Progress, Routers, Server, Settings};
use rmcp::handler::server::common::Extension;
use rmcp::model::{Implementation, InitializeResult, JsonRpcResponse, ListToolsResult, ProtocolVersion, RequestId};
use rmcp::service::{QuitReason, ServerInitializeError};
use rmcp::{ServerHandler, ServiceExt as _, tool, tool_router};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader, DuplexStream, Lines, ReadHalf, WriteHalf};
use tokio::sync::Semaphore;
use tokio::task::JoinError;
use tokio::time;
use tokio_util::task::AbortOnDropHandle;

use crate::everything::{Everything, WATCHED, everything};
use crate::{Failure, Missing};

// --- [CONSTANTS] -----------------------------------------------------------------------

const PATIENCE: Duration = Duration::from_secs(5);

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Client {
    lines: Lines<BufReader<ReadHalf<DuplexStream>>>,
    writer: WriteHalf<DuplexStream>,
    _serving: AbortOnDropHandle<Result<Result<QuitReason, JoinError>, ServerInitializeError>>,
}

impl Client {
    pub(crate) async fn opened<S>(hub: &Arc<Hub<S>>) -> Result<Self, Failure>
    where S: ServerHandler + HubService + 'static {
        Self::opened_with(hub, json!({})).await
    }

    pub(crate) async fn opened_with<S>(hub: &Arc<Hub<S>>, capabilities: Value) -> Result<Self, Failure>
    where S: ServerHandler + HubService + 'static {
        let (near, far) = tokio::io::duplex(64 << 10);
        let connection = hub.connection();
        let serving = AbortOnDropHandle::new(tokio::spawn(async move {
            let running = Box::pin(connection.serve(far)).await?;
            Ok(running.waiting().await)
        }));
        let (reader, writer) = tokio::io::split(near);
        let mut client = Self { lines: BufReader::new(reader).lines(), writer, _serving: serving };
        let params = json!({ "protocolVersion": ProtocolVersion::LATEST_WITH_INITIALIZE, "capabilities": capabilities, "clientInfo": { "name": "raw", "version": "1.0.0" } });
        client.send(json!({ "id": 0, "method": "initialize", "params": params })).await?;
        let answer: JsonRpcResponse<InitializeResult> = serde_path_to_error::deserialize(client.next().await?)?;
        assert_eq!((answer.id, answer.result.protocol_version), (RequestId::Number(0), ProtocolVersion::LATEST_WITH_INITIALIZE), "initialize succeeds on the requested version");
        client.send(json!({ "method": "notifications/initialized" })).await?;
        Ok(client)
    }

    async fn send(&mut self, mut message: Value) -> Result<(), Failure> {
        message["jsonrpc"] = json!("2.0");
        self.writer.write_all(format!("{message}\n").as_bytes()).await?;
        Ok(())
    }

    pub(crate) async fn next(&mut self) -> Result<Value, Failure> {
        let line = time::timeout(PATIENCE, self.lines.next_line()).await??.ok_or(Failure::Missing(Missing::ServerResponseLine))?;
        Ok(line.parse()?)
    }

    pub(crate) async fn asked(&mut self, id: u64, method: &str, params: Value) -> Result<Value, Failure> {
        self.send(json!({ "id": id, "method": method, "params": params })).await?;
        let answer = self.next().await?;
        assert_eq!(answer["id"], id, "{method} is answered before any other message: {answer}");
        Ok(answer)
    }

    async fn tools(&mut self, id: u64, cursor: Option<&str>) -> Result<ListToolsResult, Failure> {
        let params = cursor.map_or_else(|| json!({}), |token| json!({ "cursor": token }));
        let answer: JsonRpcResponse<ListToolsResult> = serde_path_to_error::deserialize(self.asked(id, "tools/list", params).await?)?;
        Ok(answer.result)
    }

    async fn silent(&mut self) {
        assert_matches!(time::timeout(PATIENCE, self.lines.next_line()).await, Err(_), "nothing is written once every task is idle");
    }
}

#[derive(Debug, Clone)]
struct ProgressApp;

impl Server for ProgressApp {}

#[tool_router]
impl ProgressApp {
    #[tool(description = "Reports valid, equal, regressive, and non-finite progress values")]
    async fn noisy_progress(Extension(progress): Extension<Progress>) -> String {
        stream::iter([10.0, 10.0, 5.0, f64::NAN, f64::INFINITY, 25.0])
            .for_each(async |value| {
                time::sleep(Duration::from_millis(10)).await;
                progress.report(value, Some(100.0), None);
            })
            .await;
        "done".to_owned()
    }

    #[tool(description = "Tool A")]
    fn alpha() -> String { "a".to_owned() }

    #[tool(description = "Tool B")]
    fn beta() -> String { "b".to_owned() }

    #[tool(description = "Tool C")]
    fn gamma() -> String { "c".to_owned() }

    #[tool(description = "Tool D")]
    fn delta() -> String { "d".to_owned() }

    #[tool(description = "Tool E")]
    fn epsilon() -> String { "e".to_owned() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn reached(semaphore: &Semaphore) -> Result<(), Failure> {
    time::timeout(PATIENCE, semaphore.acquire()).await??.forget();
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn cancelled_call_stops_unanswered() -> Result<(), Failure> {
    let (hub, app) = everything().await?;
    let mut client = Client::opened(&hub).await?;
    client.send(json!({ "id": 7, "method": "tools/call", "params": { "name": "test_held", "arguments": {} } })).await?;
    reached(&app.entered).await?;
    client.send(json!({ "method": "notifications/cancelled", "params": { "requestId": 7 } })).await?;
    reached(&app.cancelled).await?;
    drop(client.asked(8, "ping", json!({})).await?);
    client.silent().await;
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn cancelled_destructive_call_runs_until_it_returns() -> Result<(), Failure> {
    let (hub, app) = everything().await?;
    let mut client = Client::opened(&hub).await?;
    client.send(json!({ "id": 7, "method": "tools/call", "params": { "name": "test_kept", "arguments": {} } })).await?;
    reached(&app.entered).await?;
    client.send(json!({ "method": "notifications/cancelled", "params": { "requestId": 7 } })).await?;
    reached(&app.cancelled).await?;
    client.silent().await;
    assert_eq!(app.cancelled.available_permits(), 0, "the destructive call has not exited while its gate is closed");
    app.kept.add_permits(1);
    reached(&app.cancelled).await?;
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn progress_reported_as_a_tool_returns_is_written_before_its_result() -> Result<(), Failure> {
    let (hub, _app) = everything().await?;
    let mut client = Client::opened(&hub).await?;
    client.send(json!({ "id": 7, "method": "tools/call", "params": { "name": "test_tool_with_progress", "arguments": {}, "_meta": { "progressToken": "p" } } })).await?;
    let written = [client.next().await?, client.next().await?, client.next().await?, client.next().await?];
    assert_eq!(written.each_ref().map(|message| message["params"]["progress"].as_f64()), [Some(0.0), Some(50.0), Some(100.0), None], "each value is written in order, the last before the result");
    assert_eq!(written[3]["id"], 7, "the result follows its progress");
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn progress_drops_equal_regressive_and_non_finite_updates_and_skips_when_token_absent() -> Result<(), Failure> {
    let hub = Hub::routed(Implementation::new("progress", "1.0.0"), Settings { .. }, async |routers: Routers<ProgressApp>| {
        routers.tools(ProgressApp::tool_router())?;
        Ok(ProgressApp)
    })
    .await?;
    let mut client = Client::opened(&hub).await?;
    client.send(json!({ "id": 1, "method": "tools/call", "params": { "name": "noisy_progress", "arguments": {}, "_meta": { "progressToken": "tok" } } })).await?;
    let messages = [client.next().await?, client.next().await?, client.next().await?];
    assert_eq!(messages.each_ref().map(|msg| msg["params"]["progress"].as_f64()), [Some(10.0), Some(25.0), None], "only strictly increasing finite values advance progress");
    assert_eq!(messages[2]["id"], 1, "tool result arrives after filtered progress");

    let no_token = client.asked(2, "tools/call", json!({ "name": "noisy_progress", "arguments": {} })).await?;
    assert_eq!(no_token["result"]["content"][0]["text"], "done", "without progressToken no progress notifications are sent");
    client.silent().await;
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn resource_updates_reach_subscribers_of_that_uri_alone() -> Result<(), Failure> {
    let (hub, app) = everything().await?;
    let (mut watching, mut elsewhere) = (Client::opened(&hub).await?, Client::opened(&hub).await?);
    drop(watching.asked(1, "resources/subscribe", json!({ "uri": WATCHED })).await?);
    drop(elsewhere.asked(1, "resources/subscribe", json!({ "uri": "test://static-text" })).await?);
    app.watched.send_modify(|version| *version += 1);
    let told = watching.next().await?;
    assert_eq!((told["method"].as_str(), told["params"]["uri"].as_str()), (Some("notifications/resources/updated"), Some(WATCHED)), "a subscriber is told its resource changed");
    elsewhere.silent().await;
    drop(watching.asked(2, "resources/unsubscribe", json!({ "uri": WATCHED })).await?);
    app.watched.send_modify(|version| *version += 1);
    watching.silent().await;
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn tool_list_changes_are_told_once_and_identical_lists_never() -> Result<(), Failure> {
    let (hub, app) = everything().await?;
    let mut client = Client::opened(&hub).await?;
    let before = client.tools(1, None).await?;
    app.routers.tools(Everything::tool_router())?;
    assert_eq!(client.tools(2, None).await?, before, "an identical router lists the same tools");
    app.routers.disable("greet");
    assert_eq!(client.next().await?["method"], "notifications/tools/list_changed", "a disabled tool changes the list");
    client.silent().await;
    let (disabled, remaining): (Vec<_>, Vec<_>) = before.tools.into_iter().partition(|tool| tool.name == "greet");
    assert_matches!(disabled.as_slice(), [_], "the initial list includes one greet tool");
    assert_eq!(client.tools(3, None).await?.tools, remaining, "only the disabled tool leaves the list");
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn pagination_cursors_walk_every_tool_in_sorted_order_without_duplicates_or_drops() -> Result<(), Failure> {
    let hub = Hub::routed(Implementation::new("paged", "1.0.0"), Settings { page: const { NonZero::new(2).unwrap() }, .. }, async |routers: Routers<ProgressApp>| {
        routers.tools(ProgressApp::tool_router())?;
        Ok(ProgressApp)
    })
    .await?;
    let mut client = Client::opened(&hub).await?;
    let pages = [(["alpha", "beta"], Some("beta")), (["delta", "epsilon"], Some("epsilon")), (["gamma", "noisy_progress"], None)];
    let walked = stream::iter(iter::zip(1_u64.., pages)).map(Ok).try_fold((&mut client, None), async |(session, cursor), (request_id, (expected, next))| {
        let page = session.tools(request_id, cursor.as_deref()).await?;
        let names = page.tools.iter().map(|tool| tool.name.as_ref()).collect::<Vec<_>>();
        assert_eq!(names, expected, "each page contains the expected tool names exactly once");
        assert_eq!(page.next_cursor.as_deref(), next, "the continuation belongs to the last returned tool until the final page");
        Ok::<_, Failure>((session, page.next_cursor))
    });
    drop(walked.await?);
    Ok(())
}
