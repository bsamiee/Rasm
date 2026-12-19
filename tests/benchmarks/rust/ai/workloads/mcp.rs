use core::fmt::NumBuffer;
use core::future::ready;
use core::iter;
use core::net::Ipv4Addr;
use std::io;
use std::sync::Arc;

use criterion::Throughput;
use futures::future::join_all;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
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
use rmcp::model::{CallToolRequestParams, CallToolResponse, CallToolResult, ContentBlock, JsonObject, Resource, Tool};
use rmcp::service::{ClientServiceExt as _, RunningService};
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::{RoleClient, RoleServer, ServiceExt as _, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};
use strum::{IntoStaticStr, VariantArray};
use tokio::net::TcpListener;
use tokio_util::task::AbortOnDropHandle;
use url::Url;
use validated::Validated;

use super::{ASSET, Call, Request, discovery, runtime, spoken, text};

// --- [MODELS] --------------------------------------------------------------------------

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

struct Submission {
    request: CallToolRequestParams,
    correction: Option<(String, String)>,
}

impl Submission {
    fn new(arguments: Arguments, submission: usize, names: &[String]) -> Self {
        let planted = submission % names.len();
        let correction = match arguments {
            Arguments::Valid => None,
            Arguments::Misspelled => Some((format!("paramter_{planted:04}"), names[planted].clone())),
        };
        let fields = names.iter().enumerate().map(|(index, name)| {
            let key = correction.as_ref().filter(|_| index == planted).map_or(name, |(key, _)| key);
            (key.clone(), Value::from(index))
        });
        let request = super::tool(FORM, fields.collect());
        Self { request, correction }
    }

    fn answered<'reply>(&self, result: &'reply CallToolResult) -> Result<&'reply str, Refused> {
        let output = spoken(result)?;
        match &self.correction {
            None => Refused::unless(result.is_error != Some(true) && output == ACCEPTED, "valid arguments reach the tool"),
            Some((key, planted)) => Refused::unless(
                result.is_error == Some(true) && output.lines().any(|line| line.contains(key) && line.contains(planted)),
                "refusal names the planted parameter beside the misspelled key",
            ),
        }
        .map(|()| output)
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
    calls: Vec<(Client, Call)>,
    _server: AbortOnDropHandle<io::Result<()>>,
}

struct Submissions {
    client: RunningService<RoleClient, ()>,
    calls: Vec<Submission>,
    _server: RunningService<RoleServer, Connection<Router<Form>>>,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBMISSIONS: usize = 64;
const FORM: &str = "form";
const ACCEPTED: &str = "accepted";

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Requests {
    async fn new(request: Request, clients: usize) -> Result<Self, Refused> {
        let asset = Arc::<str>::from(text(0));
        let resource = ResourceRouter::default().resource(Resource::new(ASSET, ASSET), |held: Asset| ready(held.text.to_string()), |_| stream::pending());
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
        let server = AbortOnDropHandle::new(tokio::spawn(axum::serve(listener, axum::Router::new().nest_service("/mcp", service)).into_future()));
        let endpoint = Url::parse(&format!("http://{address}/mcp")).or_refuse("hub endpoint parses")?;
        let calls = Vec::from_fn(clients, |index| {
            let expected = match request {
                Request::ToolCall => Arc::from(text(index + 1)),
                Request::ResourceRead => asset.clone(),
            };
            (request.client(), request.call(index, &expected, expected.clone()))
        });
        Ok(Self { request, endpoint, calls, _server: server })
    }
}

impl Submissions {
    async fn new(arguments: Arguments, parameters: usize) -> Result<Self, Refused> {
        let names = Vec::from_fn(parameters, |index| format!("parameter_{index:04}"));
        let calls = Vec::from_fn(SUBMISSIONS, |index| Submission::new(arguments, index, &names));
        let properties = names.into_iter().map(|name| (name, json!({"type": "integer"}))).collect::<JsonObject>();
        let definition = Tool::new(FORM, "Accept every declared parameter", rmcp::object!({"type": "object", "properties": properties}));
        let route = ToolRoute::new_dyn(definition, |_| ready(Ok(CallToolResult::success(vec![ContentBlock::text(ACCEPTED)]).into())).boxed());
        let hub = Hub::routed(rasm_mcp::implementation!(), Settings { .. }, async |routers: Routers<Form>| {
            routers.tools(ToolRouter::new().with_route(route))?;
            Ok(Form)
        })
        .await
        .or_refuse("form hub routes its tool")?;
        let (client, server) = tokio::io::duplex(1 << 16);
        let (client, server) = tokio::join!(Box::pin(().serve_with_lifecycle(client, discovery())), Box::pin(hub.connection().serve(server)));
        let client = client.or_refuse("connect to form hub")?;
        let server = server.or_refuse("form hub serves")?;
        client.peer().call_tool(calls[0].request.clone()).await.or_refuse("first submission answered")?;
        Ok(Self { client, calls, _server: server })
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::awaited(
        runtime,
        iproduct!(Request::VARIANTS, [1_usize, 128]),
        |(&request, clients)| Id::new("hub-request", request.into(), Size::new(clients.strict_cast(), "clients")),
        async |(&request, clients)| Requests::new(request, clients).await,
        async |requests: &Requests| join_all(requests.calls.iter().map(|(http, call)| call.send(http, &requests.endpoint))).await.into_iter().collect::<Validated<Vec<_>, _>>(),
        |requests, exchanged| {
            let answers = exchanged.as_ref().ok().map_err(Refused::joining("hub exchange"))?;
            Refused::equal(answers.len(), requests.calls.len(), "one answer per client")?;
            iter::zip(&requests.calls, answers).map(|((_, call), reply)| requests.request.answered(call, reply).map(|()| &*call.expected)).process_results(|values| digest(values))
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
        |(nesting, frames)| {
            frames
                .iter()
                .map(|(name, line)| {
                    let row = Row::new([name]).value(line);
                    let detail = |local| Row::new([local]).value(line).cut(0);
                    match nesting {
                        Nesting::Flat => row,
                        Nesting::Nested => row.rows(["self", "frame", "result", "error"].map(detail)),
                    }
                })
                .collect::<Report>()
                .into_call_tool_result()
        },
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
    .chain(Case::awaited_per_call(
        runtime,
        iproduct!(Arguments::VARIANTS, [8_usize, 1024]),
        |(&arguments, parameters)| (Id::new("tool-arguments", arguments.into(), Size::new(parameters.strict_cast(), "parameters")), Throughput::Elements(SUBMISSIONS.strict_cast())),
        async |(&arguments, parameters)| Submissions::new(arguments, parameters).await,
        |submissions| submissions.calls.iter().map(|call| call.request.clone()).collect::<Vec<_>>(),
        async |submissions: &Submissions, calls| stream::iter(calls).then(|call| submissions.client.peer().call_tool(call)).try_collect::<Vec<_>>().await,
        |submissions, answers| {
            let answers = answers.as_ref().or_refuse("tool calls answered")?;
            Refused::equal(answers.len(), submissions.calls.len(), "one answer per call")?;
            iter::zip(&submissions.calls, answers).map(|(call, reply)| call.answered(reply)).process_results(|values| digest(values))
        },
    ))
}
