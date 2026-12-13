use core::error::Error;
use core::future::ready;
use std::io;

use bytes::Bytes;
use futures::{SinkExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use rand::distr::Alphanumeric;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Refuse as _, Refused, decoded, must};
use reqwest::header::{ACCEPT, CONTENT_TYPE, HeaderMap, HeaderName, HeaderValue};
use reqwest::{Client, StatusCode};
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResult, ClientCapabilities,
    ClientJsonRpcMessage, ClientRequest, ContentBlock, JsonObject, JsonRpcResponse,
    ProtocolVersion, RequestId, RequestMetaObject, RequestParamsMeta as _,
};
use rmcp::transport::common::http_header::{
    EVENT_STREAM_MIME_TYPE, HEADER_MCP_METHOD, HEADER_MCP_NAME, HEADER_MCP_PROTOCOL_VERSION,
    JSON_MIME_TYPE,
};
use serde::Deserialize;
use serde::de::{DeserializeOwned, IgnoredAny};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::runtime::{Builder, Runtime};
use tokio::sync::Mutex;
use tokio_util::codec::{Framed, LinesCodec, LinesCodecError};
use url::Url;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Deserialize)]
struct Envelope {
    id: Option<IgnoredAny>,
    method: Option<IgnoredAny>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn runtime() -> io::Result<Runtime> {
    Builder::new_current_thread().enable_all().build()
}

pub(crate) fn text(seed: usize, length: usize) -> String {
    ChaCha8Rng::seed_from_u64(seed.strict_cast())
        .sample_iter(Alphanumeric)
        .take(length)
        .map(char::from)
        .collect()
}

pub(crate) fn meta() -> RequestMetaObject {
    RequestMetaObject::with_client_context(
        ProtocolVersion::LATEST,
        rasm_mcp::implementation!(),
        ClientCapabilities::default(),
    )
}

pub(crate) fn message(id: i64, request: impl Into<ClientRequest>) -> String {
    must(serde_json::to_string(&ClientJsonRpcMessage::request(
        request.into(),
        RequestId::Number(id),
    )))
}

pub(crate) fn tool_call(id: i64, name: &'static str, arguments: JsonObject) -> String {
    let mut params = CallToolRequestParams::new(name).with_arguments(arguments);
    params.set_meta(meta());
    message(id, CallToolRequest::new(params))
}

pub(crate) fn client(method: &str, name: &str) -> Result<Client, Box<dyn Error>> {
    let accept = format!("{JSON_MIME_TYPE}, {EVENT_STREAM_MIME_TYPE}");
    let headers = Iterator::try_collect::<HeaderMap>(
        &mut [
            (ACCEPT.as_str(), accept.as_str()),
            (CONTENT_TYPE.as_str(), JSON_MIME_TYPE),
            (
                HEADER_MCP_PROTOCOL_VERSION,
                ProtocolVersion::LATEST.as_str(),
            ),
            (HEADER_MCP_METHOD, method),
            (HEADER_MCP_NAME, name),
        ]
        .into_iter()
        .map(|(key, value)| {
            Ok::<_, Box<dyn Error>>((HeaderName::try_from(key)?, HeaderValue::try_from(value)?))
        }),
    )?;
    Ok(Client::builder()
        .no_proxy()
        .http2_prior_knowledge()
        .default_headers(headers)
        .build()?)
}

pub(crate) async fn post(
    http: &Client,
    endpoint: &Url,
    body: &Bytes,
) -> reqwest::Result<(StatusCode, Bytes)> {
    let response = http
        .post(endpoint.clone())
        .body(body.clone())
        .send()
        .await?;
    Ok((response.status(), response.bytes().await?))
}

pub(crate) async fn ask<S>(
    wire: &mut Framed<S, LinesCodec>,
    request: &str,
) -> Result<String, LinesCodecError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    wire.send(request).await?;
    wire.try_filter(|line| {
        ready(matches!(
            decoded::<Envelope>(line.as_bytes(), "message envelope"),
            Ok(Envelope {
                id: Some(_),
                method: None
            })
        ))
    })
    .try_next()
    .await?
    .ok_or_else(|| io::Error::from(io::ErrorKind::UnexpectedEof).into())
}

pub(crate) async fn converse<S>(
    wire: &Mutex<Framed<S, LinesCodec>>,
    requests: impl IntoIterator<Item = &String>,
) -> Result<Vec<String>, LinesCodecError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let mut connection = wire.lock().await;
    stream::try_unfold(
        (&mut *connection, requests.into_iter()),
        async |(transport, mut pending)| match pending.next() {
            Some(request) => ask(transport, request)
                .await
                .map(|answer| Some((answer, (transport, pending)))),
            None => Ok(None),
        },
    )
    .try_collect()
    .await
}

pub(crate) fn answer<T>(body: &[u8], id: i64) -> Result<T, Refused>
where
    T: DeserializeOwned,
{
    let body = str::from_utf8(body).or_refuse("answer is UTF-8")?;
    let reply = body
        .lines()
        .filter_map(|line| line.strip_prefix("data:"))
        .map(str::trim_start)
        .chain([body])
        .find_map(|data| decoded::<JsonRpcResponse<T>>(data.as_bytes(), "JSON-RPC answer").ok());
    let reply = reply.or_refuse("JSON-RPC answer decodes")?;
    Refused::equal(reply.id, RequestId::Number(id), "request id echoed").map(|()| reply.result)
}

pub(crate) fn spoken(result: &CallToolResult) -> Result<&str, Refused> {
    result
        .content
        .iter()
        .filter_map(ContentBlock::as_text)
        .map(|block| block.text.as_str())
        .exactly_one()
        .ok()
        .or_refuse("one text block answered")
}

pub(crate) fn echoed(
    (status, body): &(StatusCode, Bytes),
    id: i64,
    expected: &str,
) -> Result<(), Refused> {
    Refused::unless(*status == StatusCode::OK, "status 200")?;
    let result = answer::<CallToolResult>(body, id)?;
    Refused::unless(result.is_error != Some(true), "tool answered without error")?;
    Refused::unless(spoken(&result)? == expected, "answered text")
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod derang;
mod mcp;
mod mcp_muxer;

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    mcp::cases()
        .chain(derang::cases())
        .chain(mcp_muxer::cases())
}
