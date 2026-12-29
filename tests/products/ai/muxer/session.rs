use core::future::ready;
use core::time::Duration;
use std::error::Report;

use futures::{StreamExt as _, future, stream};
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResult, ClientCapabilities, ClientConfig, ContentBlock, ElicitRequestParams, ElicitResult, ElicitationAction, ErrorData, Implementation,
    JsonObject, ProgressNotificationParam, ServerResult, TextContent,
};
use rmcp::service::{ClientLifecycleMode, ClientServiceExt as _, NotificationContext, PeerRequestOptions, QuitReason, RequestContext, RequestHandle, RunningService, ServiceError};
use rmcp::transport::StreamableHttpClientTransport;
use rmcp::transport::streamable_http_client::StreamableHttpClientTransportConfig;
use rmcp::{ClientHandler, RoleClient, object};
use serde_json::json;
use sysinfo::Pid;
use tokio::sync::mpsc;
use tokio::time;
use validated::Validated;

use super::errors::TestError;

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug)]
struct Agent {
    answer: &'static str,
    progress: mpsc::Sender<ProgressNotificationParam>,
}

impl ClientHandler for Agent {
    fn get_info(&self) -> ClientConfig { ClientConfig::new(ClientCapabilities::builder().enable_elicitation().build(), Implementation::new("agent", "0.0.0")) }

    fn create_elicitation(&self, request: ElicitRequestParams, _: RequestContext<RoleClient>) -> impl Future<Output = Result<ElicitResult, ErrorData>> + Send + '_ {
        ready(Ok(match request {
            ElicitRequestParams::FormElicitationParams { .. } => ElicitResult::new(ElicitationAction::Accept).with_content(json!({ "answer": self.answer })),
            _ => ElicitResult::new(ElicitationAction::Decline),
        }))
    }

    async fn on_progress(&self, params: ProgressNotificationParam, _: NotificationContext<RoleClient>) {
        self.progress.send(params).await.unwrap_or_else(|error| tracing::trace!(error = %Report::new(error), "progress receiver closed"));
    }
}

pub(super) struct Session {
    client: RunningService<RoleClient, Agent>,
    pub(super) progress: mpsc::Receiver<ProgressNotificationParam>,
}

impl Session {
    pub(super) async fn open(http: &reqwest::Client, config: StreamableHttpClientTransportConfig, answer: &'static str, lifecycle: ClientLifecycleMode) -> Result<Self, TestError> {
        let (reports, progress) = mpsc::channel(1);
        let transport = StreamableHttpClientTransport::with_client(http.clone(), config);
        let starting = Agent { answer, progress: reports }.serve_with_lifecycle(transport, lifecycle);
        let client = time::timeout(Duration::from_secs(10), Box::pin(starting)).await?.map_err(Box::new)?;
        Ok(Self { client, progress })
    }

    pub(super) async fn close(self) -> Result<(), TestError> {
        drop(self.progress);
        match self.client.cancel().await? {
            QuitReason::JoinError(error) => Err(error.into()),
            _ => Ok(()),
        }
    }

    pub(super) async fn close_all(sessions: impl IntoIterator<Item = Self>) -> Result<(), TestError> { super::joined(sessions.into_iter().map(Self::close)).await.map(drop) }

    pub(super) async fn call(&self, tool: &'static str, arguments: JsonObject) -> Result<String, TestError> {
        let mut result = self.client.call_tool(CallToolRequestParams::new(tool).with_arguments(arguments)).await?;
        match &mut result {
            CallToolResult { is_error: None | Some(false), content: deref!([ContentBlock::Text(TextContent { text, .. })]), .. } => Ok(core::mem::take(text)),
            _ => Err(TestError::Tool { tool, result: Box::new(result) }),
        }
    }

    pub(super) async fn ask(&self) -> Result<String, TestError> { self.call("ask", object!({ "question": "who" })).await }

    pub(super) async fn pid(&self) -> Result<Pid, TestError> { Ok(self.call("whoami", JsonObject::new()).await?.parse()?) }

    pub(super) async fn start_slow(&self, millis: u64, steps: u32, options: PeerRequestOptions) -> Result<RequestHandle<RoleClient>, ServiceError> {
        let request = CallToolRequest::new(CallToolRequestParams::new("slow").with_arguments(object!({ "millis": millis, "steps": steps })));
        self.client.send_cancellable_request(request.into(), options).await
    }

    pub(super) async fn slow(&mut self, millis: u64, steps: u32) -> Result<(), TestError> {
        let wait = Duration::from_secs(5);
        let handle = self.start_slow(millis, steps, PeerRequestOptions::with_timeout(wait)).await?;
        let token = handle.progress_token.clone();

        let read = stream::poll_fn(|context| self.progress.poll_recv(context)).take(steps as usize).collect::<Vec<_>>();
        let (response, observed) = future::join(handle.await_response(), time::timeout(wait, read)).await;
        let (result, mut reports) = Validated::from(response.map_err(TestError::from)).map2(observed.map_err(TestError::from).into(), |result, reports| (result, reports)).ok()?;
        reports.sort_unstable_by(|left, right| left.progress.total_cmp(&right.progress));
        let fields = reports.iter().map(|reported| (&reported.progress_token, reported.progress, reported.total));
        let expected = (1..=steps).map(|step| (&token, f64::from(step), Some(f64::from(steps))));
        assert!(fields.eq(expected), "expected progress for {token:?} over all {steps} steps, received {reports:?}");

        match result {
            ServerResult::CallToolResult(answer) => {
                assert_eq!((answer.is_error, answer.content), (Some(false), vec![ContentBlock::text("done")]), "slow tool completes after reporting");
                Ok(())
            }
            _ => Err(ServiceError::UnexpectedResponse.into()),
        }
    }
}
