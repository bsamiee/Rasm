use core::fmt::Display;
use core::future::ready;
use core::time::Duration;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::error::Report;
use std::process::ExitCode;

use clap::{Parser, ValueEnum};
use futures::future::OptionFuture;
use futures::stream::BoxStream;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use jiff::fmt::friendly::SpanParser;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::handler::server::tool::{InputResponses, IntoCallToolResult as _, ToolCallContext, ToolRouter};
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{
    CallToolRequestParams, CallToolResponse, ElicitRequest, ElicitRequestParams, ElicitResult, ElicitationAction, ElicitationSchema, InputRequest, InputRequiredResult, ListToolsResult,
    PaginatedRequestParams, ProgressNotificationParam, ProtocolVersion, ServerCapabilities, ServerConfig,
};
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, ServerHandler, ServiceError, ServiceExt as _, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use tokio::time;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, ValueEnum)]
enum Speaks {
    #[default]
    Both,
    Legacy,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about = "Stdio MCP server with settable protocol versions, start failure, progress, input requests, and time past end of input")]
pub(super) struct Arguments {
    #[arg(long, value_name = "STATUS", num_args = 0..=1, default_missing_value = "7", help = "Exit with STATUS, 7 when omitted, before serving, after one event on standard error")]
    fail_start: Option<u8>,
    #[arg(long, value_enum, default_value_t, help = "Protocol versions the server answers")]
    speaks: Speaks,
    #[arg(long, value_name = "DURATION", default_value = "0s", value_parser = |text: &str| SpanParser::new().parse_unsigned_duration(text), help = "Time to run after stdin closes")]
    linger: Duration,
}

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
struct Fixture {
    tools: ToolRouter<Self>,
    speaks: Speaks,
}

impl Arguments {
    pub(super) async fn serve(self, mut signals: BoxStream<'static, ()>) -> ExitCode {
        match self.fail_start {
            Some(status) => {
                tracing::error!(status, "fixture refuses to start");
                ExitCode::from(status)
            }
            None => match (Fixture { tools: Fixture::tool_router(), speaks: self.speaks }).serve(rmcp::transport::stdio()).await {
                Err(error) => {
                    tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), "fixture handshake failed");
                    ExitCode::from(4)
                }
                Ok(running) => tokio::select! {
                    _ = signals.next() => ExitCode::SUCCESS,
                    () = running.waiting().then(|_| time::sleep(self.linger)) => ExitCode::SUCCESS,
                },
            },
        }
    }
}

#[tool_router]
impl Fixture {
    #[tool(description = "Return the text")]
    fn echo(Parameters(Echo { text }): Parameters<Echo>) -> String { text }

    #[tool(description = "Sleep in steps, reporting progress after each")]
    async fn slow(Parameters(Slow { millis, steps }): Parameters<Slow>, context: RequestContext<RoleServer>) -> Result<String, ErrorData> {
        let (delay, total, token) = (Duration::from_millis(millis).checked_div(steps).unwrap_or_default(), f64::from(steps), context.meta.get_progress_token());
        stream::iter(1..=steps)
            .then(async |step| {
                context.ct.run_until_cancelled(time::sleep(delay)).await.ok_or_else(|| ErrorData::internal_error("cancelled", None))?;
                let report = token.clone().map(|token| context.peer.notify_progress(ProgressNotificationParam::new(token, f64::from(step)).with_total(total)));
                OptionFuture::from(report).await.transpose().map(drop).map_err(tool_failure)
            })
            .try_collect::<()>()
            .await?;
        Ok("done".to_owned())
    }

    #[tool(description = "Ask the client a question and return its answer: an input-required result on 2026-07-28, an elicitation request before it")]
    async fn ask(Parameters(Ask { question }): Parameters<Ask>, InputResponses(responses): InputResponses, context: RequestContext<RoleServer>) -> Result<CallToolResponse, ErrorData> {
        const KEY: &str = "answer";
        let requested_schema = ElicitationSchema::builder().required_string(KEY).build().map_err(tool_failure)?;
        let asked = ElicitRequestParams::FormElicitationParams { meta: None, message: question, requested_schema };
        let replied = |answered: ElicitResult| {
            match (answered.action, answered.content) {
                (ElicitationAction::Accept, Some(content)) => serde_path_to_error::deserialize::<_, Answer>(content).map(|Answer { answer }| answer).map_err(tool_failure)?,
                _ => "unanswered".to_owned(),
            }
            .into_call_tool_result()
        };
        match responses.as_ref().and_then(|responses| responses.get(KEY)) {
            Some(response) => serde_path_to_error::deserialize(response).map_err(tool_failure).and_then(replied),
            None if context.protocol_version().is_some_and(|version| !version.has_initialize()) =>
                InputRequiredResult::from_input_requests(BTreeMap::from([(KEY.to_owned(), InputRequest::Elicitation(ElicitRequest::new(asked)))])).into_call_tool_result(),
            None => context
                .peer
                .create_elicitation(asked)
                .await
                .map_err(|error| match error {
                    ServiceError::McpError(refused) => refused,
                    other => tool_failure(other),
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

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tool_failure(error: impl Display) -> ErrorData { ErrorData::internal_error(error.to_string(), None) }
