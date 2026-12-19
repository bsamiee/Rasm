use core::assert_matches;
use core::future::ready;
use core::num::NonZero;
use core::panic::Location;
use core::time::Duration;
use std::sync::Arc;

use futures::{SinkExt as _, Stream, StreamExt as _, TryStreamExt as _, stream};
use rasm_mcp::routing::{Router, Server, Settings};
use rasm_mcp::{Hub, McpError, Progress, Publisher};
use rmcp::handler::server::common::{Extension, schema_for_empty_input};
use rmcp::handler::server::tool::{IntoCallToolResult, ToolRoute};
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResponse, CallToolResult, CancelledNotification, CancelledNotificationParam, ClientCapabilities, ClientJsonRpcMessage, ClientRequest, ContentBlock,
    EmptyResult, Implementation, InitializeRequest, InitializeRequestParams, InitializeResult, InitializedNotification, JsonObject, JsonRpcMessage, ListToolsRequest, ListToolsResult,
    PaginatedRequestParams, PingRequest, ProgressToken, ProtocolVersion, Request, RequestId, RequestMetaObject, ServerNotification, ServerRequest, SubscribeRequestParams, TextContent, Tool,
    UnsubscribeRequestParams,
};
use rmcp::service::QuitReason;
use rmcp::transport::async_rw::JsonRpcMessageCodec;
use rmcp::{ErrorData, ServerHandler, ServiceExt as _, tool, tool_router};
use rstest::rstest;
use serde::de::DeserializeOwned;
use serde_json::Value;
use tokio::io::{DuplexStream, ReadHalf, WriteHalf};
use tokio::time;
use tokio_util::codec::{FramedRead, FramedWrite};
use tokio_util::task::AbortOnDropHandle;

use crate::errors::Failure;
use crate::everything::{Everything, WATCHED, everything};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
enum CallCancellation {
    Stops,
    RunsUntilReleased,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PATIENCE: Duration = Duration::from_secs(5);

// --- [SERVICES] ------------------------------------------------------------------------

pub(super) struct Client {
    reader: FramedRead<ReadHalf<DuplexStream>, JsonRpcMessageCodec<JsonRpcMessage<ServerRequest, Value, ServerNotification>>>,
    writer: FramedWrite<WriteHalf<DuplexStream>, JsonRpcMessageCodec<ClientJsonRpcMessage>>,
    serving: AbortOnDropHandle<Result<QuitReason, Failure>>,
}

impl Client {
    pub(super) async fn opened<S>(hub: &Arc<Hub<S>>) -> Result<Self, Failure>
    where S: ServerHandler + Publisher {
        Self::opened_with(hub, ClientCapabilities::default()).await
    }

    pub(super) async fn opened_with<S>(hub: &Arc<Hub<S>>, capabilities: ClientCapabilities) -> Result<Self, Failure>
    where S: ServerHandler + Publisher {
        let (near, far) = tokio::io::duplex(64 << 10);
        let connection = hub.connection();
        let serving = AbortOnDropHandle::new(tokio::spawn(async move {
            let running = Box::pin(connection.serve(far)).await.map_err(Box::new)?;
            match running.waiting().await? {
                QuitReason::JoinError(error) => Err(error.into()),
                reason => Ok(reason),
            }
        }));
        let (reader, writer) = tokio::io::split(near);
        let mut client = Self { reader: FramedRead::new(reader, JsonRpcMessageCodec::new()), writer: FramedWrite::new(writer, JsonRpcMessageCodec::new()), serving };
        let params = InitializeRequestParams::new(capabilities, Implementation::new("test-client", "1.0.0")).with_protocol_version(ProtocolVersion::LATEST_WITH_INITIALIZE);
        let answer: InitializeResult = client.asked(0, InitializeRequest::new(params)).await?;
        assert_eq!(answer.protocol_version, ProtocolVersion::LATEST_WITH_INITIALIZE, "initialize succeeds on the requested version");
        client.writer.send(ClientJsonRpcMessage::notification(InitializedNotification::default().into())).await?;
        Ok(client)
    }

    async fn send(&mut self, id: i64, request: impl Into<ClientRequest>) -> Result<(), Failure> {
        self.writer.send(ClientJsonRpcMessage::request(request.into(), RequestId::Number(id))).await?;
        Ok(())
    }

    pub(super) async fn close(self) -> Result<(), Failure> {
        let Self { reader, writer, serving } = self;
        drop((reader, writer));
        match time::timeout(PATIENCE, serving).await??? {
            QuitReason::Closed => Ok(()),
            reason => Err(reason.into()),
        }
    }

    async fn next(&mut self) -> Result<JsonRpcMessage<ServerRequest, Value, ServerNotification>, Failure> {
        match time::timeout(PATIENCE, self.reader.next()).await? {
            Some(message) => Ok(message?),
            None => Err(time::timeout(PATIENCE, &mut self.serving).await???.into()),
        }
    }

    pub(super) fn messages(&mut self) -> impl Stream<Item = Result<JsonRpcMessage<ServerRequest, Value, ServerNotification>, Failure>> {
        stream::try_unfold(self, async |client| Ok(Some((client.next().await?, client))))
    }

    pub(super) async fn answer(&mut self, id: i64, request: impl Into<ClientRequest>) -> Result<Result<Value, ErrorData>, Failure> {
        self.send(id, request).await?;
        self.response(id).await
    }

    async fn response(&mut self, id: i64) -> Result<Result<Value, ErrorData>, Failure> {
        let (answer, received) = self.next().await?.into_result().ok_or(Location::caller())?;
        assert_eq!(received, Some(RequestId::Number(id)), "request {id} is answered before any other request");
        Ok(answer)
    }

    pub(super) async fn asked<T>(&mut self, id: i64, request: impl Into<ClientRequest>) -> Result<T, Failure>
    where T: DeserializeOwned {
        Ok(serde_path_to_error::deserialize(self.answer(id, request).await??)?)
    }

    pub(super) async fn tools(&mut self, id: i64, cursor: Option<String>) -> Result<ListToolsResult, Failure> {
        self.asked(id, ListToolsRequest::with_param(PaginatedRequestParams::default().with_cursor(cursor))).await
    }

    async fn progress(&mut self, id: i64, tool: &'static str, expected: &[f64]) -> Result<(), Failure> {
        let token = ProgressToken(RequestId::String(tool.into()));
        let mut params = CallToolRequestParams::new(tool).with_arguments(JsonObject::new());
        params.meta = Some(RequestMetaObject::with_progress_token(token.clone()));
        self.send(id, CallToolRequest::new(params)).await?;
        self.messages()
            .zip(stream::iter(expected.iter().copied()))
            .take(expected.len())
            .map(|(message, expected)| {
                assert_matches!(
                    message?.into_notification(),
                    Some(ServerNotification::ProgressNotification(report)) if report.params.progress.to_bits() == expected.to_bits() && report.params.progress_token == token,
                    "progress {expected} preceding response to request {id}",
                );
                Ok::<_, Failure>(())
            })
            .try_collect::<()>()
            .await?;
        let result: CallToolResult = serde_path_to_error::deserialize(self.response(id).await??)?;
        assert_ne!(result.is_error, Some(true), "the tool completes successfully after reporting progress");
        Ok(())
    }

    async fn silent(&mut self) {
        assert_matches!(time::timeout(PATIENCE, self.reader.next()).await, Err(_), "nothing is written once every task is idle");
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
pub(super) fn completed_text(response: impl IntoCallToolResult) -> Result<(Option<bool>, String), Failure> {
    let result = match response.into_call_tool_result()? {
        CallToolResponse::Complete(result) => Ok(result),
        _ => Err(Location::caller()),
    }?;
    match <[_; 1]>::try_from(result.content) {
        Ok([ContentBlock::Text(TextContent { text, .. })]) => Ok((result.is_error, text)),
        _ => Err(Location::caller().into()),
    }
}

async fn progress_hub(settings: Settings) -> Result<Arc<Hub<Router<ProgressApp>>>, McpError> {
    Hub::routed(Implementation::new("progress", "1.0.0"), settings, async |routers| {
        let mut tools = ProgressApp::tool_router();
        [("alpha", "a"), ("beta", "b"), ("gamma", "c"), ("delta", "d"), ("epsilon", "e")].into_iter().for_each(|(name, value)| {
            let descriptor = Tool::new(name, format!("Tool {}", value.to_ascii_uppercase()), schema_for_empty_input());
            tools.add_route(ToolRoute::new_dyn(descriptor, move |_| Box::pin(ready(Ok(CallToolResult::success(vec![ContentBlock::text(value)]).into())))));
        });
        routers.tools(tools)?;
        Ok(ProgressApp)
    })
    .await
}

#[rstest]
#[case::stops_unanswered("test_held", CallCancellation::Stops)]
#[case::destructive_runs_until_released("test_kept", CallCancellation::RunsUntilReleased)]
#[tokio::test(start_paused = true)]
async fn cancelled_call(#[case] tool: &'static str, #[case] cancellation: CallCancellation) -> Result<(), Failure> {
    let (hub, app) = everything().await?;
    let mut client = Client::opened(&hub).await?;
    let id = 7;
    client.send(id, CallToolRequest::new(CallToolRequestParams::new(tool).with_arguments(JsonObject::new()))).await?;
    time::timeout(PATIENCE, app.entered.cancelled()).await?;
    let cancelled = CancelledNotification::new(CancelledNotificationParam::new(Some(RequestId::Number(id)), None));
    client.writer.send(ClientJsonRpcMessage::notification(cancelled.into())).await?;
    let completed = match cancellation {
        CallCancellation::Stops => app.left.cancelled(),
        CallCancellation::RunsUntilReleased => {
            time::timeout(PATIENCE, app.cancelled.cancelled()).await?;
            client.silent().await;
            assert!(!app.left.is_cancelled(), "the destructive call remains in flight while its gate is closed");
            app.release.cancel();
            app.left.cancelled()
        }
    };
    time::timeout(PATIENCE, completed).await?;
    client.asked::<EmptyResult>(id + 1, PingRequest::default()).await?;
    client.silent().await;
    client.close().await
}

#[tokio::test(start_paused = true)]
async fn progress_reported_as_a_tool_returns_is_written_before_its_result() -> Result<(), Failure> {
    let (hub, _app) = everything().await?;
    let mut client = Client::opened(&hub).await?;
    client.progress(7, "test_tool_with_progress", &[0.0, 50.0, 100.0]).await?;
    client.close().await
}

#[tokio::test(start_paused = true)]
async fn progress_drops_equal_regressive_and_non_finite_updates_and_skips_when_token_absent() -> Result<(), Failure> {
    let hub = progress_hub(Settings { .. }).await?;
    let mut client = Client::opened(&hub).await?;
    client.progress(1, "noisy_progress", &[10.0, 25.0]).await?;
    let no_token: CallToolResult = client.asked(2, CallToolRequest::new(CallToolRequestParams::new("noisy_progress").with_arguments(JsonObject::new()))).await?;
    assert_matches!(no_token.content.first().and_then(ContentBlock::as_text), Some(content) if content.text == "done", "without progressToken the tool returns its result");
    client.silent().await;
    client.close().await
}

#[tokio::test(start_paused = true)]
async fn resource_updates_reach_subscribers_of_that_uri_alone() -> Result<(), Failure> {
    let (hub, app) = everything().await?;
    let (mut watching, mut elsewhere) = (Client::opened(&hub).await?, Client::opened(&hub).await?);
    watching.asked::<EmptyResult>(1, ClientRequest::SubscribeRequest(Request::new(SubscribeRequestParams::new(WATCHED)))).await?;
    elsewhere.asked::<EmptyResult>(1, ClientRequest::SubscribeRequest(Request::new(SubscribeRequestParams::new("test://static-text")))).await?;
    app.watched.send_replace(());
    assert_matches!(
        watching.next().await?.into_notification(),
        Some(ServerNotification::ResourceUpdatedNotification(changed)) if changed.params.uri == WATCHED,
        "a subscriber is told its resource changed",
    );
    elsewhere.silent().await;
    watching.asked::<EmptyResult>(2, ClientRequest::UnsubscribeRequest(Request::new(UnsubscribeRequestParams::new(WATCHED)))).await?;
    app.watched.send_replace(());
    watching.silent().await;
    assert_matches!(tokio::join!(watching.close(), elsewhere.close()), (Ok(()), Ok(())), "both peers close cleanly");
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
    assert_matches!(client.next().await?.into_notification(), Some(ServerNotification::ToolListChangedNotification(_)), "a disabled tool changes the list");
    client.silent().await;
    let (disabled, remaining): (Vec<_>, Vec<_>) = before.tools.into_iter().partition(|tool| tool.name == "greet");
    assert_matches!(disabled.as_slice(), [_], "the initial list includes one greet tool");
    assert_eq!(client.tools(3, None).await?.tools, remaining, "only the disabled tool leaves the list");
    client.close().await
}

#[tokio::test(start_paused = true)]
async fn pagination_cursors_walk_every_tool_in_sorted_order_without_duplicates_or_drops() -> Result<(), Failure> {
    let hub = progress_hub(Settings { page: const { NonZero::new(2).unwrap() }, .. }).await?;
    let mut client = Client::opened(&hub).await?;
    let first = client.tools(1, None).await?;
    let second = client.tools(2, first.next_cursor.clone()).await?;
    let third = client.tools(3, second.next_cursor.clone()).await?;
    let pages = [first, second, third];
    let names = pages.each_ref().map(|page| page.tools.iter().map(|tool| tool.name.as_ref()).collect::<Vec<&str>>());
    assert_eq!(names, [["alpha", "beta"], ["delta", "epsilon"], ["gamma", "noisy_progress"]], "each page contains the expected tool names exactly once");
    assert_eq!(pages.each_ref().map(|page| page.next_cursor.as_deref()), [Some("beta"), Some("epsilon"), None], "the continuation belongs to the last returned tool until the final page");
    client.close().await
}
