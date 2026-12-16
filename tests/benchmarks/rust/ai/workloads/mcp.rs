use core::future::ready;
use core::iter;
use core::net::Ipv4Addr;
use std::io;
use std::sync::Arc;

use bytes::Bytes;
use criterion::Throughput;
use futures::future::{join, join_all};
use futures::{FutureExt as _, stream};
use itertools::{Itertools, iproduct};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest};
use rasm_mcp::{Connection, Hub, McpError, Report, ResourceRouter, Router, Routers, Row, Server, Settings};
use reqwest::{Client, StatusCode};
use rmcp::handler::server::tool::{IntoCallToolResult as _, ToolRoute, ToolRouter};
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{
    CallToolRequestMethod, CallToolResponse, CallToolResult, ConstString as _, ContentBlock, JsonObject, ReadResourceRequest, ReadResourceRequestMethod, ReadResourceRequestParams, ReadResourceResult,
    Resource, ResourceContents, Tool, object,
};
use rmcp::service::RunningService;
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::{RoleServer, ServiceExt as _, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::json;
use strum::{IntoStaticStr, VariantArray};
use tokio::io::DuplexStream;
use tokio::net::TcpListener;
use tokio::sync::Mutex;
use tokio::task::JoinSet;
use tokio_util::codec::{Framed, LinesCodec};
use url::Url;
use validated::Validated;

use super::{answer, ask, client, converse, echoed, message, meta, post, runtime, spoken, text, tool_call};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Request {
    ToolCall,
    ResourceRead,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Nesting {
    Flat,
    Nested,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Arguments {
    Valid,
    Misspelled,
}

impl Request {
    fn answered(self, answered: &(StatusCode, Bytes), id: i64, expected: &str) -> Result<(), Refused> {
        match self {
            Self::ToolCall => echoed(answered, id, expected),
            Self::ResourceRead => {
                Refused::unless(answered.0 == StatusCode::OK, "status 200")?;
                let read = answer::<ReadResourceResult>(&answered.1, id)?;
                let contents = read.contents.iter().filter_map(|contents| match contents {
                    ResourceContents::TextResourceContents { text, .. } => Some(text.as_str()),
                    _ => None,
                });
                Refused::equal(contents.exactly_one().or_refuse("one text resource read")?, expected, "resource text read")
            }
        }
    }
}

impl Nesting {
    fn row(self, name: &str, line: u32) -> Row {
        match self {
            Self::Flat => Row::new([name]).value(line),
            Self::Nested => Row::new([name]).value(line).rows(["self", "frame", "result", "error"].map(|local| Row::new([local]).value(line).cut(0))),
        }
    }
}

impl Arguments {
    fn misspelled(self, submission: usize, parameters: usize) -> Option<(String, String)> {
        let planted = submission % parameters;
        matches!(self, Self::Misspelled).then(|| (format!("paramter_{planted:04}"), parameter(planted)))
    }

    fn submitted(self, submission: usize, parameters: usize) -> String {
        let (planted, misspelled) = (submission % parameters, self.misspelled(submission, parameters));
        let arguments = (0..parameters).map(|index| {
            let key = misspelled.as_ref().filter(|_| index == planted).map_or_else(|| parameter(index), |(key, _)| key.clone());
            (key, json!(index))
        });
        tool_call((submission + 1).strict_cast(), FORM, arguments.collect())
    }

    fn answered(self, submission: usize, parameters: usize, answered: &str) -> Result<String, Refused> {
        let result = answer::<CallToolResult>(answered.as_bytes(), (submission + 1).strict_cast())?;
        let spoken = spoken(&result)?;
        match self.misspelled(submission, parameters) {
            None => Refused::unless(result.is_error != Some(true) && spoken == ACCEPTED, "valid arguments reach the tool"),
            Some((key, planted)) => Refused::unless(
                result.is_error == Some(true) && spoken.lines().any(|line| line.contains(&key) && line.contains(&planted)),
                "refusal names the planted parameter beside the misspelled key",
            ),
        }
        .map(|()| spoken.to_owned())
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBMISSIONS: usize = 64;
const TEXT: usize = 1 << 10;
const ECHO: &str = "echo";
const ASSET: &str = "memory://asset";
const FORM: &str = "form";
const ACCEPTED: &str = "accepted";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Deserialize, JsonSchema)]
struct Echo {
    text: String,
}

#[derive(Debug, Clone)]
struct Asset {
    text: Arc<str>,
}

impl Server for Asset {}

#[tool_router]
impl Asset {
    #[tool(description = "Return the text it receives")]
    fn echo(Parameters(Echo { text }): Parameters<Echo>) -> String { text }
}

#[derive(Debug, Clone)]
struct Form;

impl Server for Form {}

// --- [SERVICES] ------------------------------------------------------------------------

struct Requests {
    request: Request,
    endpoint: Url,
    calls: Vec<(Client, Bytes, String)>,
    _server: JoinSet<io::Result<()>>,
}

struct Submissions {
    wire: Mutex<Framed<DuplexStream, LinesCodec>>,
    arguments: Arguments,
    parameters: usize,
    calls: Vec<String>,
    _served: RunningService<RoleServer, Connection<Router<Form>>>,
}

fn parameter(index: usize) -> String { format!("parameter_{index:04}") }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::awaited(
        runtime,
        iproduct!(Request::VARIANTS, [1_usize, 128]),
        |(&request, clients)| Id::new("hub-request", request.into(), Size::new(clients.strict_cast(), "clients")),
        async |(&request, clients)| {
            let asset = text(0, TEXT);
            let shared = Arc::<str>::from(asset.as_str());
            let resource = ResourceRouter::default().resource(Resource::new(ASSET, ASSET), |held: Asset| ready(String::from(&*held.text)), |_| stream::pending());
            let hub = Hub::routed(rasm_mcp::implementation!(), Settings { .. }, async |routers: Routers<Asset>| {
                routers.tools(Asset::tool_router())?;
                routers.resources(resource)?;
                Ok::<_, McpError>(Asset { text: shared })
            })
            .await
            .or_refuse("asset hub routes its tool and resource")?;
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.or_refuse("hub socket bound")?;
            let address = listener.local_addr().or_refuse("hub socket reports its address")?;
            let service = hub.http(address, Arc::new(LocalSessionManager::default()), StreamableHttpServerConfig::default());
            let mut server = JoinSet::new();
            drop(server.spawn(axum::serve(listener, axum::Router::new().nest_service("/mcp", service)).into_future()));
            let endpoint = Url::parse(&format!("http://{address}/mcp")).or_refuse("hub endpoint parses")?;
            Ok(Requests {
                request,
                endpoint,
                calls: Vec::from_fn(clients, |index| match request {
                    Request::ToolCall => {
                        let sent = text(index + 1, TEXT);
                        (client(CallToolRequestMethod::VALUE, ECHO), Bytes::from(tool_call(index.strict_cast(), ECHO, object(json!({"text": sent})))), sent)
                    }
                    Request::ResourceRead => (
                        client(ReadResourceRequestMethod::VALUE, ASSET),
                        Bytes::from(message(index.strict_cast(), ReadResourceRequest::new(ReadResourceRequestParams::new(ASSET).with_meta(meta())))),
                        asset.clone(),
                    ),
                }),
                _server: server,
            })
        },
        async |requests: &Requests| join_all(requests.calls.iter().map(|(http, body, _)| post(http, &requests.endpoint, body))).await.into_iter().collect::<Validated<Vec<_>, _>>(),
        |requests, exchanged| {
            let answers = match exchanged {
                Validated::Good(answers) => Ok(answers),
                Validated::Fail(errors) => Err(Refused::from(format!("hub exchange: {}", errors.iter().format("\n")))),
            }?;
            Refused::equal(answers.len(), requests.calls.len(), "one answer per client")?;
            iter::zip(&requests.calls, answers).zip(0..).try_for_each(|(((_, _, expected), answered), id)| requests.request.answered(answered, id, expected))?;
            Ok(digest(requests.calls.iter().map(|(_, _, expected)| expected)))
        },
    )
    .chain(
        Case::new(
            iproduct!(Nesting::VARIANTS, [100_usize, 10_000]),
            |(&nesting, count)| Id::new("report-layout", nesting.into(), Size::new(count.strict_cast(), "rows")),
            |(&nesting, count)| {
                let mut generator = ChaCha8Rng::seed_from_u64(count.strict_cast());
                let frames = iter::repeat_with(|| {
                    let module = generator.random_range(0..64_u32);
                    let function = generator.random_range(0..1000_u32);
                    (format!("module_{module:02}::function_{function:03}"), generator.random_range(1..10_000_u32))
                })
                .take(count)
                .collect_vec();
                (nesting, frames)
            },
            |(nesting, frames)| frames.iter().map(|(name, line)| nesting.row(name, *line)).collect::<Report>().into_call_tool_result(),
            |(_, frames), laid| {
                let rendered = match laid.as_ref().or_refuse("report layout")? {
                    CallToolResponse::Complete(result) => spoken(result),
                    _ => Err(Refused::from("layout answers a complete result")),
                }?;
                let top = rendered.lines().filter(|line| !line.starts_with(' ')).collect_vec();
                let shown = iter::zip(&top, frames).take_while(|&(line, (name, at))| line.rsplit_once(": ") == Some((name.as_str(), at.to_string().as_str()))).count();
                let hidden = frames.len() - shown;
                Refused::unless(shown > 0, "first row shown")?;
                match top.get(shown..) {
                    Some([]) => Refused::equal(hidden, 0, "rows neither shown nor counted"),
                    Some([summary]) => Refused::unless(hidden > 0 && Itertools::contains(&mut summary.split_whitespace(), hidden.to_string().as_str()), "summary counts the hidden rows"),
                    _ => Err(Refused::from("lines past the shown rows and their summary")),
                }?;
                Ok(digest([rendered]))
            },
        )
        .map(Case::concurrent),
    )
    .chain(
        Case::awaited(
            runtime,
            iproduct!(Arguments::VARIANTS, [8_usize, 1024]),
            |(&arguments, parameters)| (Id::new("tool-arguments", arguments.into(), Size::new(parameters.strict_cast(), "parameters")), Throughput::Elements(SUBMISSIONS.strict_cast())),
            async |(&arguments, parameters)| {
                let properties = (0..parameters).map(|index| (parameter(index), json!({"type": "integer"}))).collect::<JsonObject>();
                let definition = Tool::new(FORM, "Accept every declared parameter", object(json!({"type": "object", "properties": properties})));
                let route = ToolRoute::new_dyn(definition, |_| ready(Ok(CallToolResult::success(vec![ContentBlock::text(ACCEPTED)]).into())).boxed());
                let hub = Hub::routed(rasm_mcp::implementation!(), Settings { .. }, async |routers: Routers<Form>| {
                    routers.tools(ToolRouter::new().with_route(route))?;
                    Ok::<_, McpError>(Form)
                })
                .await
                .or_refuse("form hub routes its tool")?;
                let calls = (0..SUBMISSIONS).map(|submission| arguments.submitted(submission, parameters)).collect_vec();
                let (near, far) = tokio::io::duplex(1 << 16);
                let mut wire = Framed::new(near, LinesCodec::new());
                let (served, warmed) = join(Box::pin(hub.connection().serve(far)), ask(&mut wire, &calls[0])).await;
                warmed.or_refuse("first submission answered")?;
                Ok(Submissions { wire: Mutex::new(wire), arguments, parameters, calls, _served: served.or_refuse("form hub serves")? })
            },
            async |submissions: &Submissions| converse(&submissions.wire, &submissions.calls).await,
            |submissions, answers| {
                let answers = answers.as_ref().or_refuse("tool calls answered")?;
                Refused::equal(answers.len(), submissions.calls.len(), "one answer per call")?;
                let texts = answers.iter().enumerate().map(|(submission, answered)| submissions.arguments.answered(submission, submissions.parameters, answered));
                texts.process_results(|texts| digest(texts))
            },
        )
        .map(Case::concurrent),
    )
}
