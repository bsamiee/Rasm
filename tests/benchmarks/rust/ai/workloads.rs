use core::future::ready;
use core::iter;
use core::time::Duration;
use std::io;

use bytes::Bytes;
use futures::{SinkExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use rand::SeedableRng as _;
use rand::distr::{Alphanumeric, SampleString as _};
use rand::rngs::ChaCha8Rng;
use rasm_bench::{Case, Refuse as _, Refused, decoded, digest, must};
use reqwest::header::{ACCEPT, CONTENT_TYPE, HeaderName, HeaderValue};
use reqwest::{Client, StatusCode};
use rmcp::model::{
    CallToolRequest, CallToolRequestMethod, CallToolRequestParams, CallToolResult, ClientCapabilities, ClientJsonRpcMessage, ClientRequest, ConstString as _, ContentBlock, JsonObject,
    JsonRpcResponse, ProtocolVersion, ReadResourceRequestMethod, ReadResourceResult, RequestId, RequestMetaObject, RequestParamsMeta as _, ResourceContents,
};
use rmcp::transport::common::http_header::{EVENT_STREAM_MIME_TYPE, HEADER_MCP_METHOD, HEADER_MCP_NAME, HEADER_MCP_PROTOCOL_VERSION, JSON_MIME_TYPE};
use serde::Deserialize;
use serde::de::IgnoredAny;
use strum::{IntoStaticStr, VariantArray};
use tempfile::TempDir;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::process::Command;
use tokio::runtime::{Builder, Runtime};
use tokio::sync::Mutex;
use tokio_util::codec::{Framed, LinesCodec, LinesCodecError};
use url::Url;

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
            (ACCEPT.as_str(), accept.as_str()),
            (CONTENT_TYPE.as_str(), JSON_MIME_TYPE),
            (HEADER_MCP_PROTOCOL_VERSION, ProtocolVersion::LATEST.as_str()),
            (HEADER_MCP_METHOD, method),
            (HEADER_MCP_NAME, name),
        ]
        .map(|(key, value)| (must(HeaderName::try_from(key)), must(HeaderValue::try_from(value))));
        must(Client::builder().no_proxy().http2_prior_knowledge().default_headers(headers.into_iter().collect()).build())
    }

    fn answered(self, (status, body): &(StatusCode, Bytes), id: i64, expected: &str) -> Result<(), Refused> {
        Refused::unless(*status == StatusCode::OK, "status 200")?;
        let body = str::from_utf8(body).or_refuse("answer is UTF-8")?;
        match self {
            Self::ToolCall => {
                let result = answer::<CallToolResult>(body, id)?;
                Refused::unless(result.is_error != Some(true), "tool answered without error")?;
                Refused::unless(spoken(&result)? == expected, "answered text")
            }
            Self::ResourceRead => {
                let read = answer::<ReadResourceResult>(body, id)?;
                let contents = read.contents.iter().filter_map(|contents| match contents {
                    ResourceContents::TextResourceContents { text, .. } => Some(text.as_str()),
                    _ => None,
                });
                Refused::equal(contents.exactly_one().or_refuse("one text resource read")?, expected, "resource text read")
            }
        }
    }

    fn responses<P, T>(self, calls: &[(P, Bytes, T)], answers: &[(StatusCode, Bytes)]) -> Result<u64, Refused>
    where T: AsRef<str> {
        iter::zip(calls, answers).zip(0..).map(|(((_, _, expected), answered), id)| self.answered(answered, id, expected.as_ref()).map(|()| expected.as_ref())).process_results(|texts| digest(texts))
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ECHO: &str = "echo";
const ASSET: &str = "memory://asset";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Deserialize)]
struct Envelope {
    id: Option<IgnoredAny>,
    method: Option<IgnoredAny>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn runtime() -> io::Result<Runtime> { Builder::new_current_thread().enable_all().build() }

fn fixture(executable: &str, folder: &TempDir) -> Command {
    let mut command = rasm_testing::isolated(executable, folder.path());
    command.arg("--output-dir").arg(folder.path()).stderr(std::process::Stdio::null());
    command
}

fn text(seed: usize) -> String { Alphanumeric.sample_string(&mut ChaCha8Rng::seed_from_u64(seed.strict_cast()), 1 << 10) }

fn meta() -> RequestMetaObject { RequestMetaObject::with_client_context(ProtocolVersion::LATEST, rasm_mcp::implementation!(), ClientCapabilities::default()) }

fn message(id: i64, request: impl Into<ClientRequest>) -> String { must(serde_json::to_string(&ClientJsonRpcMessage::request(request.into(), RequestId::Number(id)))) }

fn tool_call(id: i64, name: &'static str, arguments: JsonObject) -> String {
    let mut params = CallToolRequestParams::new(name).with_arguments(arguments);
    params.set_meta(meta());
    message(id, CallToolRequest::new(params))
}

fn echo(id: usize, seed: usize) -> (Bytes, String) {
    let sent = text(seed);
    (Bytes::from(tool_call(id.strict_cast(), ECHO, rmcp::object!({"text": sent}))), sent)
}

async fn post(http: &Client, endpoint: &Url, body: &Bytes) -> reqwest::Result<(StatusCode, Bytes)> {
    let response = http.post(endpoint.clone()).body(body.clone()).send().await?;
    Ok((response.status(), response.bytes().await?))
}

async fn ask<S>(wire: &mut Framed<S, LinesCodec>, request: &str) -> Result<String, LinesCodecError>
where S: AsyncRead + AsyncWrite + Unpin {
    wire.send(request).await?;
    wire.try_filter_map(|line| {
        let envelope = decoded::<Envelope>(line.as_bytes(), "message envelope").map_err(|error| LinesCodecError::from(io::Error::other(error)));
        ready(envelope.map(|Envelope { id, method }| (id.is_some() && method.is_none()).then_some(line)))
    })
    .try_next()
    .await?
    .ok_or_else(|| io::Error::from(io::ErrorKind::UnexpectedEof).into())
}

async fn converse<S>(wire: &Mutex<Framed<S, LinesCodec>>, requests: impl IntoIterator<Item = &String>) -> Result<Vec<String>, LinesCodecError>
where S: AsyncRead + AsyncWrite + Unpin {
    stream::try_unfold((wire.lock().await, requests.into_iter()), async |(mut transport, mut pending)| match pending.next() {
        Some(request) => Ok(Some((ask(&mut transport, request).await?, (transport, pending)))),
        None => Ok(None),
    })
    .try_collect()
    .await
}

fn answer<'body, T>(body: &'body str, id: i64) -> Result<T, Refused>
where T: Deserialize<'body> {
    let decode = |data: &'body str| decoded::<JsonRpcResponse<T>>(data.as_bytes(), "JSON-RPC answer");
    let events = body.lines().filter_map(|line| line.strip_prefix("data:")).map(str::trim_start);
    let reply = events.map(decode).find_or_last(Result::is_ok).unwrap_or_else(|| decode(body))?;
    Refused::equal(reply.id, RequestId::Number(id), "request id echoed").map(|()| reply.result)
}

fn spoken(result: &CallToolResult) -> Result<&str, Refused> {
    result.content.iter().filter_map(ContentBlock::as_text).map(|block| block.text.as_str()).exactly_one().or_refuse("one text block answered")
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod derang;
mod http;
mod mcp;
mod mcp_muxer;

pub(super) fn cases() -> impl Iterator<Item = Case> {
    let processes = derang::cases().chain(mcp_muxer::cases()).map(|case| case.pooled().measured_for(Duration::from_secs(20)));
    mcp::cases().chain(http::cases()).chain(processes)
}
