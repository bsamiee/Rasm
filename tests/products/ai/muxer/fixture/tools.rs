use core::future::ready;
use core::time::Duration;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::error::Report;
use std::process::ExitCode;

use clap::ValueEnum;
use futures::future::OptionFuture;
use futures::stream::BoxStream;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::handler::server::tool::{InputResponses, ToolCallContext, ToolRouter};
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{
    CallToolRequestParams, CallToolResponse, CallToolResult, ContentBlock, ElicitRequest, ElicitRequestParams, ElicitResult, ElicitationAction, ElicitationSchema, InputRequest, InputRequiredResult,
    ListToolsResult, PaginatedRequestParams, ProgressNotificationParam, ProtocolVersion, ServerCapabilities, ServerConfig,
};
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, ServerHandler, ServiceError, ServiceExt as _, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use tokio::time;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, ValueEnum)]
pub(crate) enum Speaks {
    #[default]
    Both,
    Legacy,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Deserialize, JsonSchema)]
struct Echo {
    text: String,
}

#[derive(Debug, Deserialize, JsonSchema)]
struct Slow {
    millis: u64,
    steps: u32,
}

#[derive(Debug, Deserialize, JsonSchema)]
struct Ask {
    question: String,
}

#[derive(Debug, Deserialize)]
struct Answer {
    answer: String,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Fixture {
    tools: ToolRouter<Self>,
    speaks: Speaks,
}

#[tool_router]
impl Fixture {
    pub(crate) fn new(speaks: Speaks) -> Self { Self { tools: Self::tool_router(), speaks } }

    pub(crate) async fn run(self, linger: Duration, mut signals: BoxStream<'static, ()>) -> ExitCode {
        match self.serve(rmcp::transport::stdio()).await {
            Err(error) => {
                tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), "fixture handshake failed");
                ExitCode::from(4)
            }
            Ok(running) => tokio::select! {
                _ = signals.next() => ExitCode::SUCCESS,
                () = running.waiting().then(|_| time::sleep(linger)) => ExitCode::SUCCESS,
            },
        }
    }

    #[tool(description = "Return the text")]
    fn echo(Parameters(Echo { text }): Parameters<Echo>) -> String { text }

    #[tool(description = "Sleep in steps, reporting progress after each")]
    async fn slow(Parameters(Slow { millis, steps }): Parameters<Slow>, context: RequestContext<RoleServer>) -> Result<String, ErrorData> {
        let failed = |error: &dyn core::error::Error| ErrorData::internal_error(error.to_string(), None);
        let token = context.meta.get_progress_token();
        stream::iter(1..=steps)
            .map(Ok)
            .try_for_each(async |step| {
                context.ct.run_until_cancelled(time::sleep(Duration::from_millis(millis).checked_div(steps).unwrap_or_default())).await.ok_or_else(|| ErrorData::internal_error("cancelled", None))?;
                let notified = token.clone().map(|token| context.peer.notify_progress(ProgressNotificationParam::new(token, f64::from(step)).with_total(f64::from(steps))));
                OptionFuture::from(notified).await.transpose().map(drop).map_err(|error| failed(&error))
            })
            .await?;
        Ok("done".to_owned())
    }

    #[tool(description = "Ask the client a question and return its answer: an input-required result on 2026-07-28, an elicitation request before it")]
    async fn ask(Parameters(Ask { question }): Parameters<Ask>, InputResponses(responses): InputResponses, context: RequestContext<RoleServer>) -> Result<CallToolResponse, ErrorData> {
        const KEY: &str = "answer";
        let failed = |error: &dyn core::error::Error| ErrorData::internal_error(error.to_string(), None);
        let requested_schema = ElicitationSchema::builder().required_string(KEY).build().map_err(|error| ErrorData::internal_error(error, None))?;
        let asked = ElicitRequestParams::FormElicitationParams { meta: None, message: question, requested_schema };
        let modern = context.protocol_version().is_some_and(|version| !version.has_initialize());
        let replied = |answered: ElicitResult| -> Result<CallToolResponse, ErrorData> {
            let text = match (answered.action, answered.content) {
                (ElicitationAction::Accept, Some(content)) => serde_path_to_error::deserialize::<_, Answer>(content).map(|Answer { answer }| answer).map_err(|error| failed(&error))?,
                (..) => "unanswered".to_owned(),
            };
            Ok(CallToolResult::success(vec![ContentBlock::text(text)]).into())
        };
        match (responses.and_then(|mut responses| responses.remove(KEY)), modern) {
            (Some(response), _) => serde_path_to_error::deserialize::<_, ElicitResult>(response).map_err(|error| failed(&error)).and_then(replied),
            (None, true) => Ok(InputRequiredResult::from_input_requests(BTreeMap::from([(KEY.to_owned(), InputRequest::Elicitation(ElicitRequest::new(asked)))])).into()),
            (None, false) => context
                .peer
                .create_elicitation(asked)
                .await
                .map_err(|error| match error {
                    ServiceError::McpError(refused) => refused,
                    other => failed(&other),
                })
                .and_then(replied),
        }
    }

    #[tool(description = "Return the server process id")]
    fn whoami() -> String { std::process::id().to_string() }
}

impl ServerHandler for Fixture {
    fn get_info(&self) -> ServerConfig { ServerConfig::new(ServerCapabilities::builder().enable_tools().enable_tool_list_changed().build()) }

    fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> {
        Cow::Borrowed(match self.speaks {
            Speaks::Both => ProtocolVersion::KNOWN_VERSIONS,
            Speaks::Legacy => ProtocolVersion::known_up_to(&ProtocolVersion::LATEST_WITH_INITIALIZE),
        })
    }

    async fn call_tool(&self, request: CallToolRequestParams, context: RequestContext<RoleServer>) -> Result<CallToolResponse, ErrorData> {
        self.tools.call(ToolCallContext::new(self, request, context)).await
    }

    fn list_tools(&self, _: Option<PaginatedRequestParams>, _: RequestContext<RoleServer>) -> impl Future<Output = Result<ListToolsResult, ErrorData>> + Send {
        ready(Ok(ListToolsResult::with_all_items(self.tools.list_all())))
    }
}
