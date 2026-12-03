#![feature(default_field_values, error_reporter)]

use core::time::Duration;
use std::path::Path;
use std::process::Stdio;
use std::sync::Arc;

use claims::{assert_err, assert_ok, assert_some};
use rasm_mcp::{Hub, Router};
use rasm_testing::{Failure, Folder};
use rmcp::ServiceExt as _;
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rstest::rstest;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader, DuplexStream, Lines, ReadHalf, WriteHalf};
use tokio::net::TcpListener;
use tokio::process::Command;
use tokio::sync::Semaphore;
use tokio::time;
use tokio_util::task::AbortOnDropHandle;

use crate::everything::{Everything, WATCHED, everything};

// --- [CONSTANTS] -----------------------------------------------------------------------

const PATIENCE: Duration = Duration::from_secs(5);

// --- [SERVICES] ------------------------------------------------------------------------

struct Client {
    lines: Lines<BufReader<ReadHalf<DuplexStream>>>,
    writer: WriteHalf<DuplexStream>,
    _serving: AbortOnDropHandle<()>,
}

impl Client {
    async fn opened(hub: &Arc<Hub<Router<Everything>>>) -> Self {
        let (near, far) = tokio::io::duplex(64 << 10);
        let connection = hub.connection();
        let serving = AbortOnDropHandle::new(tokio::spawn(async move {
            assert_ok!(assert_ok!(Box::pin(connection.serve(far)).await).waiting().await);
        }));
        let (reader, writer) = tokio::io::split(near);
        let mut client = Self { lines: BufReader::new(reader).lines(), writer, _serving: serving };
        let params = json!({ "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": { "name": "raw", "version": "1.0.0" } });
        client.send(json!({ "id": 0, "method": "initialize", "params": params })).await;
        assert_eq!(client.next().await["id"], 0, "initialize is answered first");
        client.send(json!({ "method": "notifications/initialized" })).await;
        client
    }

    async fn send(&mut self, mut message: Value) {
        message["jsonrpc"] = json!("2.0");
        assert_ok!(self.writer.write_all(format!("{message}\n").as_bytes()).await);
    }

    async fn next(&mut self) -> Value {
        let line = assert_some!(assert_ok!(assert_ok!(time::timeout(PATIENCE, self.lines.next_line()).await, "the server writes within its wait")));
        assert_ok!(line.parse())
    }

    async fn asked(&mut self, id: u64, method: &str, params: Value) -> Value {
        self.send(json!({ "id": id, "method": method, "params": params })).await;
        let answer = self.next().await;
        assert_eq!(answer["id"], id, "{method} is answered before any other message: {answer}");
        answer
    }

    async fn silent(&mut self) {
        assert_err!(time::timeout(PATIENCE, self.lines.next_line()).await, "nothing is written once every task is idle");
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn reached(semaphore: &Semaphore, event: &str) { assert_ok!(assert_ok!(time::timeout(PATIENCE, semaphore.acquire()).await, "{event}")).forget(); }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod everything;

#[rstest]
#[case::revision_2025_11_25("2025-11-25")]
#[case::revision_2026_07_28("2026-07-28")]
#[tokio::test(flavor = "multi_thread")]
async fn server_meets_every_requirement(#[case] revision: &str) -> Result<(), Failure> {
    Folder::scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Folder| {
        let (hub, _app) = assert_ok!(everything().await);
        let listener = assert_ok!(TcpListener::bind("127.0.0.1:0").await);
        let address = assert_ok!(listener.local_addr());
        let service = hub.http(address, LocalSessionManager::default().into(), StreamableHttpServerConfig::default());
        let _serving = AbortOnDropHandle::new(tokio::spawn(axum::serve(listener, axum::Router::new().nest_service("/mcp", service)).into_future()));
        let mut runner = Command::new("conformance");
        runner.args(["server", "--url", &format!("http://{address}/mcp"), "--requirements", revision, "--expected-failures"]);
        runner.arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("expected-failures.yaml")).arg("--output-dir").arg(folder.path());
        let output = assert_ok!(runner.stdin(Stdio::null()).kill_on_drop(true).output().await);
        assert!(output.status.success(), "{revision}:\n{}{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
    })
    .await
}

#[tokio::test(start_paused = true)]
async fn cancelled_call_stops_unanswered() {
    let (hub, app) = assert_ok!(everything().await);
    let mut client = Client::opened(&hub).await;
    client.send(json!({ "id": 7, "method": "tools/call", "params": { "name": "test_held", "arguments": {} } })).await;
    reached(&app.entered, "the call starts").await;
    client.send(json!({ "method": "notifications/cancelled", "params": { "requestId": 7 } })).await;
    reached(&app.cancelled, "a receiver stops processing the request it was told to cancel").await;
    client.asked(8, "ping", json!({})).await;
    client.silent().await;
}

#[tokio::test(start_paused = true)]
async fn cancelled_destructive_call_runs_until_it_returns() {
    let (hub, app) = assert_ok!(everything().await);
    let mut client = Client::opened(&hub).await;
    client.send(json!({ "id": 7, "method": "tools/call", "params": { "name": "test_kept", "arguments": {} } })).await;
    reached(&app.entered, "the call starts").await;
    client.send(json!({ "method": "notifications/cancelled", "params": { "requestId": 7 } })).await;
    reached(&app.cancelled, "the call is told of its cancellation").await;
    app.kept.add_permits(1);
    reached(&app.cancelled, "the call runs on until it returns").await;
}

#[tokio::test(start_paused = true)]
async fn progress_reported_as_a_tool_returns_is_written_before_its_result() {
    let (hub, _app) = assert_ok!(everything().await);
    let mut client = Client::opened(&hub).await;
    client.send(json!({ "id": 7, "method": "tools/call", "params": { "name": "test_tool_with_progress", "arguments": {}, "_meta": { "progressToken": "p" } } })).await;
    let written = [client.next().await, client.next().await, client.next().await, client.next().await];
    assert_eq!(written.each_ref().map(|message| message["params"]["progress"].as_f64()), [Some(0.0), Some(50.0), Some(100.0), None], "each value is written in order, the last before the result");
    assert_eq!(written[3]["id"], 7, "the result follows its progress");
}

#[tokio::test(start_paused = true)]
async fn resource_updates_reach_subscribers_of_that_uri_alone() {
    let (hub, app) = assert_ok!(everything().await);
    let (mut watching, mut elsewhere) = (Client::opened(&hub).await, Client::opened(&hub).await);
    watching.asked(1, "resources/subscribe", json!({ "uri": WATCHED })).await;
    elsewhere.asked(1, "resources/subscribe", json!({ "uri": "test://static-text" })).await;
    app.watched.send_modify(|version| *version += 1);
    let told = watching.next().await;
    assert_eq!((told["method"].as_str(), told["params"]["uri"].as_str()), (Some("notifications/resources/updated"), Some(WATCHED)), "a subscriber is told its resource changed");
    elsewhere.silent().await;
    watching.asked(2, "resources/unsubscribe", json!({ "uri": WATCHED })).await;
    app.watched.send_modify(|version| *version += 1);
    watching.silent().await;
}

#[tokio::test(start_paused = true)]
async fn tool_list_changes_are_told_once_and_identical_lists_never() {
    let (hub, app) = assert_ok!(everything().await);
    let mut client = Client::opened(&hub).await;
    let before = client.asked(1, "tools/list", json!({})).await["result"]["tools"].take();
    assert_ok!(app.routers.tools(Everything::tool_router()));
    assert_eq!(client.asked(2, "tools/list", json!({})).await["result"]["tools"], before, "an identical router lists the same tools");
    app.routers.disable("greet");
    assert_eq!(client.next().await["method"], "notifications/tools/list_changed", "a disabled tool changes the list");
    client.silent().await;
    let listed = client.asked(3, "tools/list", json!({})).await;
    assert!(listed["result"]["tools"].as_array().is_some_and(|tools| tools.iter().all(|tool| tool["name"] != "greet")), "a disabled tool leaves the list: {listed}");
}
