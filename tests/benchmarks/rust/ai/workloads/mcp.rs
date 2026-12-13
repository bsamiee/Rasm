use core::error::Error;
use core::future::ready;
use core::iter;
use core::net::Ipv4Addr;
use std::sync::Arc;

use bytes::Bytes;
use futures::future::{join, join_all};
use futures::{FutureExt as _, stream};
use itertools::{Itertools as _, iproduct};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_mcp::{
    Connection, Hub, McpError, Report, ResourceRouter, Router, Routers, Row, Server, Settings,
};
use reqwest::{Client, StatusCode};
use rmcp::handler::server::tool::{IntoCallToolResult as _, ToolRoute, ToolRouter};
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{
    CallToolRequestMethod, CallToolResponse, CallToolResult, ConstString as _, ContentBlock,
    JsonObject, ReadResourceRequest, ReadResourceRequestMethod, ReadResourceRequestParams,
    ReadResourceResult, Resource, ResourceContents, Tool, object,
};
use rmcp::service::RunningService;
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::{ErrorData, RoleServer, ServiceExt as _, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::json;
use strum::{IntoStaticStr, VariantArray};
use tokio::io::DuplexStream;
use tokio::net::TcpListener;
use tokio::runtime::Runtime;
use tokio::sync::Mutex;
use tokio_util::codec::{Framed, LinesCodec, LinesCodecError};
use url::Url;

use super::{
    answer, ask, client, converse, echoed, message, meta, post, runtime, spoken, text, tool_call,
};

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

impl Arguments {
    fn call(self, submission: usize, parameters: usize) -> (String, Option<(String, String)>) {
        let planted = submission % parameters;
        let misspelled = matches!(self, Self::Misspelled)
            .then(|| (format!("paramter_{planted:04}"), parameter(planted)));
        let arguments = (0..parameters).map(|index| {
            (
                misspelled
                    .as_ref()
                    .filter(|_| index == planted)
                    .map_or_else(|| parameter(index), |(key, _)| key.clone()),
                json!(index),
            )
        });
        (
            tool_call((submission + 1).strict_cast(), FORM, arguments.collect()),
            misspelled,
        )
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLIENTS: [usize; 2] = [1, 128];
const ROWS: [usize; 2] = [100, 10_000];
const PARAMETERS: [usize; 2] = [8, 1024];
const LOCALS: [&str; 4] = ["self", "frame", "result", "error"];
const SUBMISSIONS: usize = 64;
const TEXT: usize = 1 << 10;
const DUPLEX: usize = 1 << 16;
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
    fn echo(Parameters(Echo { text }): Parameters<Echo>) -> String {
        text
    }
}

#[derive(Debug, Clone)]
struct Form;

impl Server for Form {}

// --- [SERVICES] ------------------------------------------------------------------------

struct Requests {
    request: Request,
    endpoint: Url,
    calls: Vec<(Client, Bytes, String)>,
}

struct Submissions {
    wire: Mutex<Framed<DuplexStream, LinesCodec>>,
    calls: Vec<(String, Option<(String, String)>)>,
    _served: RunningService<RoleServer, Connection<Router<Form>>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn parameter(index: usize) -> String {
    format!("parameter_{index:04}")
}

fn frames(count: usize) -> Vec<(String, u32)> {
    let mut generator = ChaCha8Rng::seed_from_u64(count.strict_cast());
    iter::repeat_with(|| {
        (
            format!(
                "module_{:02}::function_{:03}",
                generator.random_range(0..64_u32),
                generator.random_range(0..1000_u32)
            ),
            generator.random_range(1..10_000),
        )
    })
    .take(count)
    .collect()
}

fn layout(
    (nesting, frames): &(Nesting, Vec<(String, u32)>),
) -> Result<CallToolResponse, ErrorData> {
    let rows = frames.iter().map(|(name, line)| match nesting {
        Nesting::Flat => Row::new([name]).value(line),
        Nesting::Nested => Row::new([name])
            .value(line)
            .rows(LOCALS.map(|local| Row::new([local]).value(line).cut(0))),
    });
    rows.collect::<Report>().into_call_tool_result()
}

fn laid_out(
    (_, frames): &(Nesting, Vec<(String, u32)>),
    laid: &Result<CallToolResponse, ErrorData>,
) -> Result<u64, Refused> {
    let text = match laid.as_ref().or_refuse("report layout")? {
        CallToolResponse::Complete(result) => spoken(result),
        _ => Err(Refused::from("layout answers a complete result")),
    }?;
    let top = text
        .lines()
        .filter(|line| !line.starts_with(' '))
        .collect_vec();
    let shown = iter::zip(&top, frames)
        .take_while(|&(line, (name, at))| *line == format!("{name}: {at}"))
        .count();
    let hidden = frames.len() - shown;
    Refused::unless(shown > 0, "first row shown")?;
    match top.get(shown..) {
        Some([]) => Refused::equal(hidden, 0, "rows neither shown nor counted"),
        Some([summary]) => Refused::unless(
            hidden > 0
                && summary
                    .split_whitespace()
                    .any(|word| word == hidden.to_string()),
            "summary counts the hidden rows",
        ),
        _ => Err(Refused::from("lines past the shown rows and their summary")),
    }?;
    Ok(digest([text]))
}

async fn requests(request: Request, clients: usize) -> Result<Requests, Box<dyn Error>> {
    let asset = text(0, TEXT);
    let shared = Arc::<str>::from(asset.as_str());
    let hub = Hub::routed(
        rasm_mcp::implementation!(),
        Settings { .. },
        async |routers: Routers<Asset>| {
            routers.tools(Asset::tool_router())?;
            routers.resources(ResourceRouter::default().resource(
                Resource::new(ASSET, ASSET),
                |held: Asset| ready(String::from(&*held.text)),
                |_| stream::pending(),
            ))?;
            Ok::<_, McpError>(Asset { text: shared })
        },
    )
    .await?;
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let address = listener.local_addr()?;
    let service = hub.http(
        address,
        Arc::new(LocalSessionManager::default()),
        StreamableHttpServerConfig::default(),
    );
    drop(tokio::spawn(
        axum::serve(listener, axum::Router::new().nest_service("/mcp", service)).into_future(),
    ));
    let calls = (0..clients).map(|client_index| {
        let id = client_index.strict_cast();
        match request {
            Request::ToolCall => {
                let sent = text(client_index + 1, TEXT);
                Ok::<_, Box<dyn Error>>((
                    client(CallToolRequestMethod::VALUE, ECHO)?,
                    Bytes::from(tool_call(id, ECHO, object(json!({"text": sent})))),
                    sent,
                ))
            }
            Request::ResourceRead => Ok((
                client(ReadResourceRequestMethod::VALUE, ASSET)?,
                Bytes::from(message(
                    id,
                    ReadResourceRequest::new(
                        ReadResourceRequestParams::new(ASSET).with_meta(meta()),
                    ),
                )),
                asset.clone(),
            )),
        }
    });
    Ok(Requests {
        request,
        endpoint: Url::parse(&format!("http://{address}/mcp"))?,
        calls: calls.process_results(|calls| calls.collect())?,
    })
}

async fn exchange(requests: &Requests) -> reqwest::Result<Vec<(StatusCode, Bytes)>> {
    join_all(
        requests
            .calls
            .iter()
            .map(|(http, body, _)| post(http, &requests.endpoint, body)),
    )
    .await
    .into_iter()
    .process_results(|answers| answers.collect())
}

fn served(
    requests: &Requests,
    exchanged: &reqwest::Result<Vec<(StatusCode, Bytes)>>,
) -> Result<u64, Refused> {
    let answers = exchanged.as_ref().or_refuse("hub exchange")?;
    Refused::equal(answers.len(), requests.calls.len(), "one answer per client")?;
    iter::zip(&requests.calls, answers).zip(0..).try_for_each(
        |(((_, _, expected), answered), id)| match requests.request {
            Request::ToolCall => echoed(answered, id, expected),
            Request::ResourceRead => {
                Refused::unless(answered.0 == StatusCode::OK, "status 200")?;
                let read = answer::<ReadResourceResult>(&answered.1, id)?;
                let texts = read.contents.iter().filter_map(|contents| match contents {
                    ResourceContents::TextResourceContents { text, .. } => Some(text.as_str()),
                    _ => None,
                });
                Refused::unless(
                    texts.exactly_one().ok() == Some(expected.as_str()),
                    "resource text read",
                )
            }
        },
    )?;
    Ok(digest(
        requests.calls.iter().map(|(_, _, expected)| expected),
    ))
}

async fn submissions(
    arguments: Arguments,
    parameters: usize,
) -> Result<Submissions, Box<dyn Error>> {
    let properties = (0..parameters)
        .map(|index| (parameter(index), json!({"type": "integer"})))
        .collect::<JsonObject>();
    let route = ToolRoute::new_dyn(
        Tool::new(
            FORM,
            "Accept every declared parameter",
            object(json!({"type": "object", "properties": properties})),
        ),
        |_| {
            ready(Ok(CallToolResult::success(vec![ContentBlock::text(
                ACCEPTED,
            )])
            .into()))
            .boxed()
        },
    );
    let hub = Hub::routed(
        rasm_mcp::implementation!(),
        Settings { .. },
        async |routers: Routers<Form>| {
            routers.tools(ToolRouter::new().with_route(route))?;
            Ok::<_, McpError>(Form)
        },
    )
    .await?;
    let calls = (0..SUBMISSIONS)
        .map(|submission| arguments.call(submission, parameters))
        .collect_vec();
    let (near, far) = tokio::io::duplex(DUPLEX);
    let mut wire = Framed::new(near, LinesCodec::new());
    let (served, warmed) = join(
        Box::pin(hub.connection().serve(far)),
        ask(&mut wire, &calls[0].0),
    )
    .await;
    warmed?;
    Ok(Submissions {
        wire: Mutex::new(wire),
        calls,
        _served: served?,
    })
}

async fn submit(submissions: &Submissions) -> Result<Vec<String>, LinesCodecError> {
    converse(
        &submissions.wire,
        submissions.calls.iter().map(|(request, _)| request),
    )
    .await
}

fn validated(
    submissions: &Submissions,
    answers: &Result<Vec<String>, LinesCodecError>,
) -> Result<u64, Refused> {
    let answers = answers.as_ref().or_refuse("tool calls answered")?;
    Refused::equal(
        answers.len(),
        submissions.calls.len(),
        "one answer per call",
    )?;
    let texts =
        iter::zip(&submissions.calls, answers)
            .zip(1..)
            .map(|(((_, misspelled), answered), id)| {
                let result = answer::<CallToolResult>(answered.as_bytes(), id)?;
                let text = spoken(&result)?;
                let checked = match misspelled {
                    None => Refused::unless(
                        result.is_error != Some(true) && text == ACCEPTED,
                        "valid arguments reach the tool",
                    ),
                    Some((key, planted)) => Refused::unless(
                        result.is_error == Some(true)
                            && text.lines().any(|line| {
                                line.contains(key.as_str()) && line.contains(planted.as_str())
                            }),
                        "refusal names the planted parameter beside the misspelled key",
                    ),
                };
                checked.map(|()| text.to_owned())
            });
    texts.process_results(|texts| digest(texts))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let hubs = iproduct!(Request::VARIANTS, CLIENTS).map(|(&request, clients)| {
        Case::awaited(
            runtime,
            Id::new(
                "hub-request",
                request.into(),
                Size::new(clients.strict_cast(), "clients"),
            ),
            Throughput::Elements(clients.strict_cast()),
            move |runtime: &Runtime| must(runtime.block_on(requests(request, clients))),
            exchange,
            served,
        )
    });
    let layouts = iproduct!(Nesting::VARIANTS, ROWS).map(|(&nesting, rows)| {
        Case::new(
            Id::new(
                "report-layout",
                nesting.into(),
                Size::new(rows.strict_cast(), "rows"),
            ),
            Throughput::Elements(rows.strict_cast()),
            move || (nesting, frames(rows)),
            layout,
            laid_out,
        )
        .concurrent()
    });
    let validations = iproduct!(Arguments::VARIANTS, PARAMETERS).map(|(&arguments, parameters)| {
        Case::awaited(
            runtime,
            Id::new(
                "tool-arguments",
                arguments.into(),
                Size::new(parameters.strict_cast(), "parameters"),
            ),
            Throughput::Elements(SUBMISSIONS.strict_cast()),
            move |runtime: &Runtime| must(runtime.block_on(submissions(arguments, parameters))),
            submit,
            validated,
        )
        .concurrent()
    });
    hubs.chain(layouts).chain(validations)
}
