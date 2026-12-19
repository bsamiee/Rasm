use core::fmt::NumBuffer;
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
use rasm_mcp::report::{Report, Row};
use rasm_mcp::routing::resources::ResourceRouter;
use rasm_mcp::routing::{Router, Routers, Server, Settings};
use rasm_mcp::{Connection, Hub};
use reqwest::Client;
use rmcp::handler::server::tool::{IntoCallToolResult as _, ToolRoute, ToolRouter};
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{CallToolResponse, CallToolResult, ContentBlock, JsonObject, ReadResourceRequest, ReadResourceRequestParams, Resource, Tool};
use rmcp::service::RunningService;
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::{RoleServer, ServiceExt as _, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};
use strum::{IntoStaticStr, VariantArray};
use tokio::io::DuplexStream;
use tokio::net::TcpListener;
use tokio::sync::Mutex;
use tokio_util::codec::{Framed, LinesCodec};
use tokio_util::task::AbortOnDropHandle;
use url::Url;
use validated::Validated;

use super::{ASSET, Request, answer, ask, converse, echo, message, meta, post, runtime, spoken, text, tool_call};

// --- [TYPES] ---------------------------------------------------------------------------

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

impl Nesting {
    fn row(self, name: &str, line: u32) -> Row {
        let row = Row::new([name]).value(line);
        match self {
            Self::Flat => row,
            Self::Nested => row.rows(["self", "frame", "result", "error"].map(|local| Row::new([local]).value(line).cut(0))),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBMISSIONS: usize = 64;
const FORM: &str = "form";
const ACCEPTED: &str = "accepted";

// --- [MODELS] --------------------------------------------------------------------------

struct Submission {
    request: String,
    correction: Option<(String, String)>,
}

impl Submission {
    fn new(arguments: Arguments, submission: usize, names: &[String]) -> Self {
        let planted = submission % names.len();
        let misspelled = matches!(arguments, Arguments::Misspelled).then(|| format!("paramter_{planted:04}"));
        let fields = names.iter().enumerate().map(|(index, name)| {
            let key = misspelled.as_ref().filter(|_| index == planted).unwrap_or(name);
            (key.clone(), Value::from(index))
        });
        Self { request: tool_call((submission + 1).strict_cast(), FORM, fields.collect()), correction: misspelled.map(|key| (key, names[planted].clone())) }
    }

    fn answered(&self, id: i64, answered: &str) -> Result<String, Refused> {
        let result = answer::<CallToolResult>(answered, id)?;
        let spoken = spoken(&result)?;
        match &self.correction {
            None => Refused::unless(result.is_error != Some(true) && spoken == ACCEPTED, "valid arguments reach the tool"),
            Some((key, planted)) => Refused::unless(
                result.is_error == Some(true) && spoken.lines().any(|line| line.contains(key) && line.contains(planted)),
                "refusal names the planted parameter beside the misspelled key",
            ),
        }
        .map(|()| spoken.to_owned())
    }
}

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
    calls: Vec<(Client, Bytes, Arc<str>)>,
    _server: AbortOnDropHandle<io::Result<()>>,
}

struct Submissions {
    wire: Mutex<Framed<DuplexStream, LinesCodec>>,
    calls: Vec<Submission>,
    _served: RunningService<RoleServer, Connection<Router<Form>>>,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::awaited(
        runtime,
        iproduct!(Request::VARIANTS, [1_usize, 128]),
        |(&request, clients)| Id::new("hub-request", request.into(), Size::new(clients.strict_cast(), "clients")),
        async |(&request, clients)| {
            let asset = Arc::<str>::from(text(0));
            let resource = ResourceRouter::default().resource(Resource::new(ASSET, ASSET), |held: Asset| ready(String::from(&*held.text)), |_| stream::pending());
            let hub = Hub::routed(rasm_mcp::implementation!(), Settings { .. }, async |routers: Routers<Asset>| {
                routers.tools(Asset::tool_router())?;
                routers.resources(resource)?;
                Ok(Asset { text: asset.clone() })
            })
            .await
            .or_refuse("asset hub routes its tool and resource")?;
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.or_refuse("hub socket bound")?;
            let address = listener.local_addr().or_refuse("hub socket reports its address")?;
            let service = hub.http(address, Arc::new(LocalSessionManager::default()), StreamableHttpServerConfig::default());
            let server = axum::serve(listener, axum::Router::new().nest_service("/mcp", service)).into_future();
            let serving = AbortOnDropHandle::new(tokio::spawn(server));
            let endpoint = Url::parse(&format!("http://{address}/mcp")).or_refuse("hub endpoint parses")?;
            Ok(Requests {
                request,
                endpoint,
                calls: Vec::from_fn(clients, |index| {
                    let (body, expected) = match request {
                        Request::ToolCall => {
                            let (body, sent) = echo(index, index + 1);
                            (body, sent.into())
                        }
                        Request::ResourceRead => (Bytes::from(message(index.strict_cast(), ReadResourceRequest::new(ReadResourceRequestParams::new(ASSET).with_meta(meta())))), asset.clone()),
                    };
                    (request.client(), body, expected)
                }),
                _server: serving,
            })
        },
        async |requests: &Requests| join_all(requests.calls.iter().map(|(http, body, _)| post(http, &requests.endpoint, body))).await.into_iter().collect::<Validated<Vec<_>, _>>(),
        |requests, exchanged| {
            let answers = match exchanged {
                Validated::Good(answers) => Ok(answers),
                Validated::Fail(errors) => Err(Refused::from(format!("hub exchange: {}", errors.iter().format("\n")))),
            }?;
            Refused::equal(answers.len(), requests.calls.len(), "one answer per client")?;
            requests.request.responses(&requests.calls, answers)
        },
    )
    .chain(Case::new(
        iproduct!(Nesting::VARIANTS, [100_usize, 10_000]),
        |(&nesting, count)| Id::new("report-layout", nesting.into(), Size::new(count.strict_cast(), "rows")),
        |(&nesting, count)| {
            let mut generator = ChaCha8Rng::seed_from_u64(count.strict_cast());
            let frames = Vec::from_fn(count, |_| {
                let module = generator.random_range(0..64_u32);
                let function = generator.random_range(0..1000_u32);
                (format!("module_{module:02}::function_{function:03}"), generator.random_range(1..10_000_u32))
            });
            (nesting, frames)
        },
        |(nesting, frames)| frames.iter().map(|(name, line)| nesting.row(name, *line)).collect::<Report>().into_call_tool_result(),
        |(_, frames), laid| {
            let rendered = match laid.as_ref().or_refuse("report layout")? {
                CallToolResponse::Complete(result) => spoken(result),
                _ => Err(Refused::from("layout answers a complete result")),
            }?;
            let mut top = rendered.lines().filter(|line| !line.starts_with(' ')).peekable();
            let shown = frames.iter().take_while(|(name, at)| top.next_if(|line| line.rsplit_once(": ") == Some((name.as_str(), at.format_into(&mut NumBuffer::new())))).is_some()).count();
            let hidden = frames.len() - shown;
            Refused::unless(shown > 0, "first row shown")?;
            match (top.next(), top.next()) {
                (None, None) => Refused::equal(hidden, 0, "rows neither shown nor counted"),
                (Some(summary), None) =>
                    Refused::unless(hidden > 0 && Itertools::contains(&mut summary.split_whitespace(), hidden.format_into(&mut NumBuffer::new())), "summary counts the hidden rows"),
                _ => Err(Refused::from("lines past the shown rows and their summary")),
            }?;
            Ok(digest([rendered]))
        },
    ))
    .chain(Case::awaited(
        runtime,
        iproduct!(Arguments::VARIANTS, [8_usize, 1024]),
        |(&arguments, parameters)| (Id::new("tool-arguments", arguments.into(), Size::new(parameters.strict_cast(), "parameters")), Throughput::Elements(SUBMISSIONS.strict_cast())),
        async |(&arguments, parameters)| {
            let names = Vec::from_fn(parameters, |index| format!("parameter_{index:04}"));
            let calls = Vec::from_fn(SUBMISSIONS, |submission| Submission::new(arguments, submission, &names));
            let properties = names.into_iter().map(|name| (name, json!({"type": "integer"}))).collect::<JsonObject>();
            let schema = JsonObject::from_iter([("type".to_owned(), Value::from("object")), ("properties".to_owned(), Value::from(properties))]);
            let definition = Tool::new(FORM, "Accept every declared parameter", schema);
            let route = ToolRoute::new_dyn(definition, |_| ready(Ok(CallToolResult::success(vec![ContentBlock::text(ACCEPTED)]).into())).boxed());
            let hub = Hub::routed(rasm_mcp::implementation!(), Settings { .. }, async |routers: Routers<Form>| {
                routers.tools(ToolRouter::new().with_route(route))?;
                Ok(Form)
            })
            .await
            .or_refuse("form hub routes its tool")?;
            let (near, far) = tokio::io::duplex(1 << 16);
            let mut wire = Framed::new(near, LinesCodec::new());
            let (served, warmed) = join(Box::pin(hub.connection().serve(far)), ask(&mut wire, &calls[0].request)).await;
            warmed.or_refuse("first submission answered")?;
            Ok(Submissions { wire: Mutex::new(wire), calls, _served: served.or_refuse("form hub serves")? })
        },
        async |submissions: &Submissions| converse(&submissions.wire, submissions.calls.iter().map(|call| &call.request)).await,
        |submissions, answers| {
            let answers = answers.as_ref().or_refuse("tool calls answered")?;
            Refused::equal(answers.len(), submissions.calls.len(), "one answer per call")?;
            let texts = iter::zip(&submissions.calls, answers).zip(1..).map(|((call, answered), id)| call.answered(id, answered));
            texts.process_results(|texts| digest(texts))
        },
    ))
}
