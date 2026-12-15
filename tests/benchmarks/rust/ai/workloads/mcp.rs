use core::future::ready;
use core::iter;
use core::net::Ipv4Addr;
use std::io;
use std::sync::Arc;

use bytes::Bytes;
use criterion::Throughput;
use futures::future::{join, join_all};
use futures::{FutureExt as _, stream};
use itertools::{Itertools as _, iproduct};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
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
use tokio::runtime::Runtime;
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

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBMISSIONS: usize = 64;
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
    calls: Vec<(String, Option<(String, String)>)>,
    _served: RunningService<RoleServer, Connection<Router<Form>>>,
}

fn parameter(index: usize) -> String { format!("parameter_{index:04}") }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let hubs = iproduct!(Request::VARIANTS, [1_usize, 128]).map(|(&request, clients)| {
        Case::awaited(
            runtime,
            Id::new("hub-request", request.into(), Size::new(clients.strict_cast(), "clients")),
            Throughput::Elements(clients.strict_cast()),
            move |runtime: &Runtime| {
                runtime.block_on(async {
                    const TEXT: usize = 1 << 10;
                    let asset = text(0, TEXT);
                    let shared = Arc::<str>::from(asset.as_str());
                    let hub = must(
                        Hub::routed(rasm_mcp::implementation!(), Settings { .. }, async |routers: Routers<Asset>| {
                            routers.tools(Asset::tool_router())?;
                            let resource = ResourceRouter::default().resource(Resource::new(ASSET, ASSET), |held: Asset| ready(String::from(&*held.text)), |_| stream::pending());
                            routers.resources(resource)?;
                            Ok::<_, McpError>(Asset { text: shared })
                        })
                        .await,
                    );
                    let listener = must(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await);
                    let address = must(listener.local_addr());
                    let service = hub.http(address, Arc::new(LocalSessionManager::default()), StreamableHttpServerConfig::default());
                    let mut server = JoinSet::new();
                    drop(server.spawn(axum::serve(listener, axum::Router::new().nest_service("/mcp", service)).into_future()));
                    let endpoint = must(Url::parse(&format!("http://{address}/mcp")));
                    let calls = Vec::from_fn(clients, |client_index| {
                        let id = client_index.strict_cast();
                        match request {
                            Request::ToolCall => {
                                let sent = text(client_index + 1, TEXT);
                                (client(CallToolRequestMethod::VALUE, ECHO), Bytes::from(tool_call(id, ECHO, object(json!({"text": sent})))), sent)
                            }
                            Request::ResourceRead => (
                                client(ReadResourceRequestMethod::VALUE, ASSET),
                                Bytes::from(message(id, ReadResourceRequest::new(ReadResourceRequestParams::new(ASSET).with_meta(meta())))),
                                asset.clone(),
                            ),
                        }
                    });
                    Requests { request, endpoint, calls, _server: server }
                })
            },
            async |requests: &Requests| join_all(requests.calls.iter().map(|(http, body, _)| post(http, &requests.endpoint, body))).await.into_iter().collect::<Validated<Vec<_>, _>>(),
            |requests, exchanged| {
                let answers = match exchanged {
                    Validated::Good(answers) => Ok(answers),
                    Validated::Fail(errors) => Err(Refused::from(format!("hub exchange: {}", errors.iter().format("\n")))),
                }?;
                Refused::equal(answers.len(), requests.calls.len(), "one answer per client")?;
                iter::zip(&requests.calls, answers).zip(0..).try_for_each(|(((_, _, expected), answered), id)| match requests.request {
                    Request::ToolCall => echoed(answered, id, expected),
                    Request::ResourceRead => {
                        Refused::unless(answered.0 == StatusCode::OK, "status 200")?;
                        let read = answer::<ReadResourceResult>(&answered.1, id)?;
                        let contents = read.contents.iter().filter_map(|contents| match contents {
                            ResourceContents::TextResourceContents { text, .. } => Some(text.as_str()),
                            _ => None,
                        });
                        Refused::equal(contents.exactly_one().or_refuse("one text resource read")?, expected.as_str(), "resource text read")
                    }
                })?;
                Ok(digest(requests.calls.iter().map(|(_, _, expected)| expected)))
            },
        )
    });
    let layouts = iproduct!(Nesting::VARIANTS, [100_usize, 10_000]).map(|(&nesting, count)| {
        Case::new(
            Id::new("report-layout", nesting.into(), Size::new(count.strict_cast(), "rows")),
            Throughput::Elements(count.strict_cast()),
            move || {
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
            |(nesting, frames)| {
                frames
                    .iter()
                    .map(|(name, line)| match nesting {
                        Nesting::Flat => Row::new([name]).value(line),
                        Nesting::Nested => Row::new([name]).value(line).rows(["self", "frame", "result", "error"].map(|local| Row::new([local]).value(line).cut(0))),
                    })
                    .collect::<Report>()
                    .into_call_tool_result()
            },
            |(_, frames), laid| {
                let rendered = match laid.as_ref().or_refuse("report layout")? {
                    CallToolResponse::Complete(result) => spoken(result),
                    _ => Err(Refused::from("layout answers a complete result")),
                }?;
                let top = rendered.lines().filter(|line| !line.starts_with(' ')).collect_vec();
                let shown = iter::zip(&top, frames)
                    .take_while(|&(line, (name, at))| {
                        line.rsplit_once(": ").is_some_and(|(label, number)| label == name && matches!(number.as_bytes(), [b'1'..=b'9', ..]) && number.parse::<u32>().is_ok_and(|value| value == *at))
                    })
                    .count();
                let hidden = frames.len() - shown;
                Refused::unless(shown > 0, "first row shown")?;
                match top.get(shown..) {
                    Some([]) => Refused::equal(hidden, 0, "rows neither shown nor counted"),
                    Some([summary]) => Refused::unless(
                        summary.split_whitespace().any(|word| matches!(word.as_bytes(), [b'1'..=b'9', ..]) && word.parse::<usize>().is_ok_and(|value| value == hidden)),
                        "summary counts the hidden rows",
                    ),
                    _ => Err(Refused::from("lines past the shown rows and their summary")),
                }?;
                Ok(digest([rendered]))
            },
        )
        .concurrent()
    });
    let validations = iproduct!(Arguments::VARIANTS, [8_usize, 1024]).map(|(&arguments, parameters)| {
        Case::awaited(
            runtime,
            Id::new("tool-arguments", arguments.into(), Size::new(parameters.strict_cast(), "parameters")),
            Throughput::Elements(SUBMISSIONS.strict_cast()),
            move |runtime: &Runtime| {
                runtime.block_on(async {
                    let properties = (0..parameters).map(|index| (parameter(index), json!({"type": "integer"}))).collect::<JsonObject>();
                    let definition = Tool::new(FORM, "Accept every declared parameter", object(json!({"type": "object", "properties": properties})));
                    let route = ToolRoute::new_dyn(definition, |_| ready(Ok(CallToolResult::success(vec![ContentBlock::text(ACCEPTED)]).into())).boxed());
                    let hub = must(
                        Hub::routed(rasm_mcp::implementation!(), Settings { .. }, async |routers: Routers<Form>| {
                            routers.tools(ToolRouter::new().with_route(route))?;
                            Ok::<_, McpError>(Form)
                        })
                        .await,
                    );
                    let calls = (0..SUBMISSIONS)
                        .map(|submission| {
                            let planted = submission % parameters;
                            let misspelled = matches!(arguments, Arguments::Misspelled).then(|| (format!("paramter_{planted:04}"), parameter(planted)));
                            let parameters = (0..parameters).map(|index| {
                                let key = misspelled.as_ref().filter(|_| index == planted).map_or_else(|| parameter(index), |(key, _)| key.clone());
                                (key, json!(index))
                            });
                            (tool_call((submission + 1).strict_cast(), FORM, parameters.collect()), misspelled)
                        })
                        .collect_vec();
                    let (near, far) = tokio::io::duplex(1 << 16);
                    let mut wire = Framed::new(near, LinesCodec::new());
                    let (served, warmed) = join(Box::pin(hub.connection().serve(far)), ask(&mut wire, &calls[0].0)).await;
                    must(warmed);
                    Submissions { wire: Mutex::new(wire), calls, _served: must(served) }
                })
            },
            async |submissions: &Submissions| converse(&submissions.wire, submissions.calls.iter().map(|(request, _)| request)).await,
            |submissions, answers| {
                let answers = answers.as_ref().or_refuse("tool calls answered")?;
                Refused::equal(answers.len(), submissions.calls.len(), "one answer per call")?;
                let texts = iter::zip(&submissions.calls, answers).zip(1..).map(|(((_, misspelled), answered), id)| {
                    let result = answer::<CallToolResult>(answered.as_bytes(), id)?;
                    let spoken = spoken(&result)?;
                    let checked = match misspelled {
                        None => Refused::unless(result.is_error != Some(true) && spoken == ACCEPTED, "valid arguments reach the tool"),
                        Some((key, planted)) => Refused::unless(
                            result.is_error == Some(true) && spoken.lines().any(|line| line.contains(key.as_str()) && line.contains(planted.as_str())),
                            "refusal names the planted parameter beside the misspelled key",
                        ),
                    };
                    checked.map(|()| spoken.to_owned())
                });
                texts.process_results(|texts| digest(texts))
            },
        )
        .concurrent()
    });
    hubs.chain(layouts).chain(validations)
}
