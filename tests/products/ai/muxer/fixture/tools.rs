use core::future::ready;
use core::pin::pin;
use core::time::Duration;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::error::Report;
use std::io;
use std::process::ExitCode;

use clap::{Parser, ValueEnum};
use futures::future::OptionFuture;
use futures::stream::BoxStream;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use jiff::fmt::friendly::SpanParser;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::errors::{fail, refuse};
use rasm_processes::signals::Signal;
use rmcp::handler::server::tool::{InputResponses, IntoCallToolResult as _, ToolRouter};
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{
    CallToolResponse, ElicitRequest, ElicitRequestParams, ElicitResult, ElicitationAction, ElicitationSchema, InputRequest, InputRequiredResult, ListToolsResult, PaginatedRequestParams,
    ProgressNotificationParam, ProtocolVersion, ServerCapabilities, ServerConfig,
};
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, ServerHandler, ServiceExt as _, tool, tool_handler, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use tokio::time;

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [CONFIGURATION]

#[derive(Debug, Clone, Copy, Default, ValueEnum)]
enum Speaks {
    #[default]
    Both,
    Legacy,
}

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

impl Arguments {
    pub(super) async fn serve(self, signals: BoxStream<'static, Signal>) -> ExitCode {
        match self.fail_start {
            Some(status) => {
                tracing::error!(status, "fixture refuses to start");
                ExitCode::from(status)
            }
            None => {
                let fixture = Fixture { tools: Fixture::tool_router(), speaks: self.speaks };
                fixture.run(signals, self.linger).await.map_or_else(
                    |error| {
                        tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), "fixture service failed");
                        ExitCode::from(4)
                    },
                    |()| ExitCode::SUCCESS,
                )
            }
        }
    }
}

// --- [MESSAGES]

#[derive(Debug, Deserialize, JsonSchema)]
struct Ask {
    question: String,
}

#[derive(Debug, Deserialize, JsonSchema)]
struct Answer {
    answer: String,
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

// --- [SERVER]

#[derive(Debug, Clone)]
struct Fixture {
    tools: ToolRouter<Self>,
    speaks: Speaks,
}

#[tool_router]
impl Fixture {
    async fn run(self, mut signals: BoxStream<'static, Signal>, linger: Duration) -> io::Result<()> {
        let transport = cfg_select! {
            unix => rasm_processes::stdio::streams()?,
            windows => rmcp::transport::stdio(),
        };
        let running = self.serve(transport).await.map_err(io::Error::other)?;
        let stop = running.cancellation_token();
        let mut waiting = pin!(running.waiting());
        tokio::select! {
            _ = signals.next() => {
                stop.cancel();
                waiting.await.map_err(io::Error::other)?;
            }
            ended = &mut waiting => {
                ended.map_err(io::Error::other)?;
                tokio::select! {
                    _ = signals.next() => (),
                    () = time::sleep(linger) => (),
                }
            }
        }
        Ok(())
    }

    #[tool(description = "Return the text")]
    fn echo(Parameters(Echo { text }): Parameters<Echo>) -> String { text }

    #[tool(description = "Sleep in steps, reporting progress after each")]
    async fn slow(Parameters(Slow { millis, steps }): Parameters<Slow>, context: RequestContext<RoleServer>) -> Result<String, ErrorData> {
        let (delay, total, token) = (Duration::from_millis(millis).checked_div(steps).unwrap_or_default(), f64::from(steps), context.meta.get_progress_token());
        stream::iter(1..=steps)
            .then(async |step| {
                context.ct.run_until_cancelled(time::sleep(delay)).await.ok_or_else(|| ErrorData::internal_error("cancelled", None))?;
                let progress = token.clone().map(|token| context.peer.notify_progress(ProgressNotificationParam::new(token, f64::from(step)).with_total(total)));
                OptionFuture::from(progress).await.transpose().map(|_| ()).map_err(refuse)
            })
            .try_collect::<()>()
            .await?;
        Ok("done".to_owned())
    }

    #[tool(description = "Ask the client a question and return its answer: an input-required result on 2026-07-28, an elicitation request before it")]
    async fn ask(Parameters(Ask { question }): Parameters<Ask>, InputResponses(responses): InputResponses, context: RequestContext<RoleServer>) -> Result<CallToolResponse, ErrorData> {
        const KEY: &str = "answer";
        let replied = |answered: ElicitResult| {
            match (answered.action, answered.content) {
                (ElicitationAction::Accept, Some(content)) => serde_path_to_error::deserialize::<_, Answer>(content).map(|Answer { answer }| answer).map_err(fail)?,
                _ => "unanswered".to_owned(),
            }
            .into_call_tool_result()
        };
        match responses.and_then(|mut responses| responses.remove(KEY)) {
            Some(response) => serde_path_to_error::deserialize(response).map_err(fail).and_then(replied),
            None => {
                let asked = ElicitRequestParams::FormElicitationParams { meta: None, message: question, requested_schema: ElicitationSchema::from_type::<Answer>().map_err(fail)? };
                match context.protocol_version() {
                    Some(version) if !version.has_initialize() =>
                        InputRequiredResult::from_input_requests(BTreeMap::from([(KEY.to_owned(), InputRequest::Elicitation(ElicitRequest::new(asked)))])).into_call_tool_result(),
                    _ => context.peer.create_elicitation(asked).await.map_err(refuse).and_then(replied),
                }
            }
        }
    }

    #[tool(description = "Return the server process id")]
    fn whoami() -> String { std::process::id().to_string() }
}

#[tool_handler(router = self.tools)]
impl ServerHandler for Fixture {
    fn get_info(&self) -> ServerConfig { ServerConfig::new(ServerCapabilities::builder().enable_tools().enable_tool_list_changed().build()) }

    fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> {
        Cow::Borrowed(match self.speaks {
            Speaks::Both => ProtocolVersion::KNOWN_VERSIONS,
            Speaks::Legacy => ProtocolVersion::known_up_to(&ProtocolVersion::LATEST_WITH_INITIALIZE),
        })
    }

    fn list_tools(&self, _: Option<PaginatedRequestParams>, _: RequestContext<RoleServer>) -> impl Future<Output = Result<ListToolsResult, ErrorData>> + Send {
        ready(Ok(ListToolsResult::with_all_items(self.tools.list_all())))
    }
}
