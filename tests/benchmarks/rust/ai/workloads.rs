use core::future::ready;
use core::time::Duration;
use std::io;
use std::sync::Arc;

use bytes::Bytes;
use futures::TryStreamExt as _;
use futures::executor::block_on;
use http_body_util::Full;
use itertools::Itertools as _;
use rand::SeedableRng as _;
use rand::distr::{Alphanumeric, SampleString as _};
use rand::rngs::ChaCha8Rng;
use rasm_bench::{Case, Refuse as _, Refused, decoded, must};
use rasm_testing::process::isolated;
use reqwest::header::{ACCEPT, CONTENT_TYPE, HeaderName, HeaderValue};
use reqwest::{Client, StatusCode};
use rmcp::model::{
    CallToolRequest, CallToolRequestMethod, CallToolRequestParams, CallToolResult, ClientCapabilities, ClientJsonRpcMessage, ClientRequest, ConstString as _, ContentBlock, JsonObject, JsonRpcMessage,
    ProtocolVersion, ReadResourceRequest, ReadResourceRequestMethod, ReadResourceRequestParams, RequestId, RequestMetaObject, RequestParamsMeta as _, ResourceContents, ServerJsonRpcMessage,
    ServerResult,
};
use rmcp::service::ClientLifecycleMode;
use rmcp::transport::common::http_header::{EVENT_STREAM_MIME_TYPE, HEADER_MCP_METHOD, HEADER_MCP_NAME, HEADER_MCP_PROTOCOL_VERSION, JSON_MIME_TYPE};
use sse_stream::SseStream;
use strum::{IntoStaticStr, VariantArray};
use tempfile::TempDir;
use tokio::process::Command;
use tokio::runtime::{Builder, Runtime};
use url::Url;

// --- [MODULES] -------------------------------------------------------------------------

mod derang;
mod http;
mod mcp;
mod mcp_muxer;

// --- [VALUES] --------------------------------------------------------------------------

const ASSET: &str = "memory://asset";
const ECHO: &str = "echo";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Request {
    ToolCall,
    ResourceRead,
}

impl Request {
    fn client(self) -> Client {
        let (method, name) = match self {
            Self::ToolCall => (CallToolRequestMethod::VALUE, ECHO),
            Self::ResourceRead => (ReadResourceRequestMethod::VALUE, ASSET),
        };
        let accept = format!("{JSON_MIME_TYPE}, {EVENT_STREAM_MIME_TYPE}");
        let headers = [
            (ACCEPT, must(HeaderValue::from_str(&accept))),
            (CONTENT_TYPE, HeaderValue::from_static(JSON_MIME_TYPE)),
            (must(HeaderName::try_from(HEADER_MCP_PROTOCOL_VERSION)), must(HeaderValue::from_str(ProtocolVersion::LATEST.as_str()))),
            (must(HeaderName::try_from(HEADER_MCP_METHOD)), HeaderValue::from_static(method)),
            (must(HeaderName::try_from(HEADER_MCP_NAME)), HeaderValue::from_static(name)),
        ];
        must(Client::builder().no_proxy().http2_prior_knowledge().default_headers(headers.into_iter().collect()).build())
    }

    fn call(self, id: usize, text: &str, expected: Arc<str>) -> Call {
        let meta = RequestMetaObject::with_client_context(ProtocolVersion::LATEST, rasm_mcp::implementation!(), ClientCapabilities::default());
        let request = match self {
            Self::ToolCall => {
                let mut params = tool(ECHO, rmcp::object!({"text": text}));
                params.set_meta(meta);
                ClientRequest::from(CallToolRequest::new(params))
            }
            Self::ResourceRead => ClientRequest::from(ReadResourceRequest::new(ReadResourceRequestParams::new(ASSET).with_meta(meta))),
        };
        let id = RequestId::Number(id.strict_cast());
        let body = Bytes::from(must(serde_json::to_vec(&ClientJsonRpcMessage::request(request, id.clone()))));
        Call { id, body, expected }
    }

    fn answered(self, call: &Call, reply: &Reply) -> Result<(), Refused> {
        match (self, reply.result(&call.id)?) {
            (Self::ToolCall, ServerResult::CallToolResult(result)) => {
                Refused::unless(result.is_error != Some(true), "tool answered without error")?;
                Refused::equal(spoken(&result)?, &*call.expected, "answered text")
            }
            (Self::ResourceRead, ServerResult::ReadResourceResult(result)) => {
                let contents = result.contents.iter().filter_map(|contents| match contents {
                    ResourceContents::TextResourceContents { text, .. } => Some(text.as_str()),
                    _ => None,
                });
                Refused::equal(contents.exactly_one().or_refuse("one text resource read")?, &*call.expected, "resource text read")
            }
            (Self::ToolCall | Self::ResourceRead, _) => Err("MCP reply matches the request result type".into()),
        }
    }
}

struct Call {
    id: RequestId,
    body: Bytes,
    expected: Arc<str>,
}

impl Call {
    async fn send(&self, http: &Client, endpoint: &Url) -> reqwest::Result<Reply> {
        let response = http.post(endpoint.clone()).body(self.body.clone()).send().await?;
        Ok(Reply { status: response.status(), content: response.headers().get(CONTENT_TYPE).cloned(), body: response.bytes().await? })
    }
}

struct Reply {
    status: StatusCode,
    content: Option<HeaderValue>,
    body: Bytes,
}

impl Reply {
    fn result(&self, expected: &RequestId) -> Result<ServerResult, Refused> {
        Refused::equal(self.status, StatusCode::OK, "HTTP reply status")?;
        let response = |message: ServerJsonRpcMessage| match message {
            JsonRpcMessage::Response(reply) => Refused::equal(&reply.id, expected, "echoed request id").map(|()| Some(reply.result)),
            JsonRpcMessage::Error(reply) => Err(Refused::from(format!("MCP request {expected}: {}", reply.error))),
            JsonRpcMessage::Notification(_) | JsonRpcMessage::Request(_) => Ok(None),
        };
        let decode = |bytes: &[u8]| decoded::<ServerJsonRpcMessage>(bytes, "MCP reply").and_then(response);
        let content = self.content.as_ref().and_then(|content| content.to_str().ok()).and_then(|content| content.split(';').next()).map(str::trim);
        match content {
            Some(content) if content.eq_ignore_ascii_case(EVENT_STREAM_MIME_TYPE) => block_on(
                SseStream::new(Full::new(&*self.body))
                    .map_err(|source| Refused::from(format!("MCP event stream: {source}")))
                    .try_filter_map(|event| ready(event.data.filter(|data| !data.trim().is_empty()).map(|data| decode(data.as_bytes())).transpose().map(Option::flatten)))
                    .try_next(),
            )?,
            Some(content) if content.eq_ignore_ascii_case(JSON_MIME_TYPE) => decode(&self.body)?,
            _ => None,
        }
        .or_refuse("HTTP reply contains an MCP result")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn spoken(result: &CallToolResult) -> Result<&str, Refused> {
    result.content.iter().filter_map(ContentBlock::as_text).map(|block| block.text.as_str()).exactly_one().or_refuse("one text block answered")
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn fixture(executable: &str, folder: &TempDir) -> io::Result<Command> {
    let mut command = isolated(executable, folder.path())?;
    command.arg("--output-dir").arg(folder.path()).stderr(std::process::Stdio::null());
    Ok(command)
}

fn runtime() -> io::Result<Runtime> { Builder::new_current_thread().enable_all().build() }

fn discovery() -> ClientLifecycleMode { ClientLifecycleMode::Discover { preferred_versions: vec![ProtocolVersion::LATEST] } }

fn text(seed: usize) -> String { Alphanumeric.sample_string(&mut ChaCha8Rng::seed_from_u64(seed.strict_cast()), 1 << 10) }

fn tool(name: &'static str, arguments: JsonObject) -> CallToolRequestParams { CallToolRequestParams::new(name).with_arguments(arguments) }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    let processes = derang::cases().chain(mcp_muxer::cases()).map(|case| case.pooled().measured_for(Duration::from_secs(20)));
    mcp::cases().chain(http::cases()).chain(processes)
}
