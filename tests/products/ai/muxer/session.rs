use core::future::ready;
use core::time::Duration;
use std::error::Report;

use futures::{StreamExt as _, future, stream};
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResult, ClientCapabilities, ClientConfig, ContentBlock, ElicitRequestParams, ElicitResult, ElicitationAction, ErrorData, Implementation,
    JsonObject, ProgressNotificationParam, ServerResult, TextContent,
};
use rmcp::service::{ClientLifecycleMode, ClientServiceExt as _, NotificationContext, PeerRequestOptions, RequestContext, RunningService, ServiceError};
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
pub(super) struct Agent {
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
    pub(super) client: RunningService<RoleClient, Agent>,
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

    pub(super) async fn close_all(sessions: impl IntoIterator<Item = Self>) -> Result<(), TestError> {
        future::join_all(sessions.into_iter().map(|session| session.client.cancel()))
            .await
            .into_iter()
            .map(|result| result.map_err(TestError::from))
            .collect::<Validated<Vec<_>, _>>()
            .ok()
            .map(drop)
            .map_err(TestError::from)
    }

    pub(super) async fn call(&self, tool: &'static str, arguments: JsonObject) -> Result<String, TestError> {
        let result = self.client.call_tool(CallToolRequestParams::new(tool).with_arguments(arguments)).await?;
        match result {
            CallToolResult { is_error: Some(true), .. } => Err(TestError::Tool { tool, result: Box::new(result) }),
            mut result => match result.content.as_mut_slice() {
                [ContentBlock::Text(TextContent { text, .. })] => Ok(core::mem::take(text)),
                _ => Err(TestError::Tool { tool, result: Box::new(result) }),
            },
        }
    }

    pub(super) async fn pid(&self) -> Result<Pid, TestError> { Ok(self.call("whoami", JsonObject::new()).await?.parse()?) }

    pub(super) async fn slow(&mut self, millis: u64, steps: u32) -> Result<(), TestError> {
        let request = CallToolRequest::new(CallToolRequestParams::new("slow").with_arguments(object!({ "millis": millis, "steps": steps })));
        let handle = self.client.send_cancellable_request(request.into(), PeerRequestOptions::with_timeout(Duration::from_secs(5))).await?;
        let token = handle.progress_token.clone();

        let read = stream::poll_fn(|context| self.progress.poll_recv(context)).take(steps as usize).collect::<Vec<_>>();
        let (response, observed) = future::join(handle.await_response(), time::timeout(Duration::from_secs(5), read)).await;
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
