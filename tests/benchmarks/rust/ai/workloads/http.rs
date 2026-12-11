use core::iter::repeat_with;
use core::net::Ipv4Addr;
use core::time::Duration;
use std::borrow::Cow;
use std::io;
use std::sync::Arc;

use futures::{StreamExt as _, TryStreamExt as _, stream};
use reqwest::{Client, StatusCode, Version};
use rmcp::model::ProtocolVersion;
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::transport::common::http_header::{HEADER_MCP_METHOD, HEADER_MCP_NAME, HEADER_MCP_PROTOCOL_VERSION};
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::net::TcpListener;
use tokio::task::{JoinSet, yield_now};
use tokio_util::sync::CancellationToken;
use tokio_util::task::AbortOnDropHandle;
use xxhash_rust::xxh3::xxh3_64;

use super::{Contention, Outcome, RpcMessage, WORKERS, decode, ordered_digest, require};
use crate::server::{ASSET_URI, hub};

// --- [TYPES] ----------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(crate) enum Method {
    Echo,
    Resource,
}

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct TextItem {
    text: String,
}

#[derive(Deserialize)]
struct ResourceItem {
    uri: String,
    text: String,
}

#[derive(Deserialize)]
struct MethodResult {
    #[serde(rename = "isError", default)]
    is_error: bool,
    #[serde(default)]
    content: Vec<TextItem>,
    #[serde(default)]
    contents: Vec<ResourceItem>,
}

// --- [OPERATIONS] -----------------------------------------------------------------------

impl Method {
    #[must_use]
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Echo => "tools/call",
            Self::Resource => "resources/read",
        }
    }

    const fn target(self) -> &'static str {
        match self {
            Self::Echo => "echo",
            Self::Resource => ASSET_URI,
        }
    }

    fn params(self, payload: &str) -> Value {
        let meta = json!({
            "io.modelcontextprotocol/protocolVersion": ProtocolVersion::LATEST,
            "io.modelcontextprotocol/clientInfo": {"name": "bench-client", "version": "1"},
            "io.modelcontextprotocol/clientCapabilities": {}
        });
        match self {
            Self::Echo => {
                json!({"name": self.target(), "arguments": {"text": payload}, "_meta": meta})
            }
            Self::Resource => json!({"uri": self.target(), "_meta": meta}),
        }
    }

    fn content(self, result: &MethodResult) -> Outcome<&str> {
        match self {
            Self::Echo => {
                require(!result.is_error && result.content.len() == 1, || "echo tool returned an error")?;
                result.content.first().map(|item| item.text.as_str()).ok_or_else(|| io::Error::other("echo response had no text").into())
            }
            Self::Resource => {
                let item = result.contents.first().filter(|_| result.contents.len() == 1).ok_or_else(|| io::Error::other("resource response had no text"))?;
                require(item.uri == ASSET_URI, || "unexpected resource URI")?;
                Ok(item.text.as_str())
            }
        }
    }
}

pub(crate) fn client() -> Outcome<Client> { Ok(Client::builder().no_proxy().http2_prior_knowledge().timeout(Duration::from_secs(30)).build()?) }

pub(crate) fn payload(bytes: usize, identity: Option<usize>) -> String {
    const ASSET: &str = "architectural-sample:brick,concrete,glass,steel\n";
    let pattern = match identity {
        Some(id) => Cow::Owned(format!("{id:04}:{ASSET}")),
        None => Cow::Borrowed(ASSET),
    };
    pattern.bytes().cycle().take(bytes).map(char::from).collect()
}

pub(crate) async fn call(client: &Client, url: &str, method: Method, id: usize, text: &str, expected: &str) -> Outcome<u64> {
    let response = client
        .post(url)
        .header("Accept", "application/json, text/event-stream")
        .header(HEADER_MCP_PROTOCOL_VERSION, ProtocolVersion::LATEST.as_str())
        .header(HEADER_MCP_METHOD, method.name())
        .header(HEADER_MCP_NAME, method.target())
        .json(&json!({"jsonrpc": "2.0", "id": id, "method": method.name(), "params": method.params(text)}))
        .send()
        .await?;
    require(response.status() == StatusCode::OK, || format!("MCP HTTP status {}", response.status()))?;
    require(response.version() == Version::HTTP_2, || "MCP response did not use HTTP/2")?;
    let sse = response.headers().get("content-type").and_then(|value| value.to_str().ok()).is_some_and(|value| value.starts_with("text/event-stream"));
    let body = response.text().await?;
    let answer = if sse {
        let messages = body.lines().filter_map(|line| line.strip_prefix("data:")).map(|line| decode::<RpcMessage<MethodResult>>(line.trim_start().as_bytes())).collect::<Outcome<Vec<_>>>()?;
        let mut replies = messages.into_iter().filter(|message| message.id.is_some());
        let reply = replies.next().ok_or_else(|| io::Error::other("no JSON-RPC reply in event stream"))?;
        require(replies.next().is_none(), || "event stream returned duplicate JSON-RPC replies")?;
        reply
    } else {
        decode::<RpcMessage<MethodResult>>(body.as_bytes())?
    };
    require(answer.jsonrpc == "2.0" && answer.id == Some(id) && answer.error.is_none(), || format!("MCP request {id} returned an invalid response ID or error"))?;
    let result = answer.result.as_ref().ok_or_else(|| io::Error::other(format!("MCP request {id} returned no result")))?;
    let actual = method.content(result)?;
    require(actual == expected, || format!("MCP request {id} returned different synthetic text"))?;
    Ok(xxh3_64(actual.as_bytes()))
}

pub(crate) async fn loopback(method: Method, clients: usize, bytes: usize, contention: Contention) -> Outcome<u64> {
    let asset = payload(bytes, None);
    let hub = hub(Arc::from(asset.as_str()), None).await?;
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let address = listener.local_addr()?;
    let cancel = CancellationToken::new();
    let cancel_on_drop = cancel.clone().drop_guard();
    let config = StreamableHttpServerConfig::default().with_legacy_session_mode(false).with_json_response(true).with_cancellation_token(cancel.clone());
    let router = axum::Router::new().nest_service("/mcp", hub.http(address, Arc::new(LocalSessionManager::default()), config));
    let busy_workers = match contention {
        Contention::Idle => 0,
        Contention::Busy => 2 * WORKERS,
    };
    let workers = repeat_with(|| {
        let ended = cancel.clone();
        async move {
            while !ended.is_cancelled() {
                yield_now().await;
            }
        }
    })
    .take(busy_workers)
    .collect::<JoinSet<_>>();
    let serving = AbortOnDropHandle::new(tokio::spawn(async move { axum::serve(listener, router).with_graceful_shutdown(cancel.cancelled_owned()).await }));
    let url = format!("http://{address}/mcp");
    let hashes = stream::iter(0..clients)
        .map(|id| {
            let (url, asset) = (&url, &asset);
            async move {
                let text = match method {
                    Method::Echo => Cow::Owned(payload(bytes, Some(id))),
                    Method::Resource => Cow::Borrowed(asset.as_str()),
                };
                call(&client()?, url, method, id, &text, &text).await
            }
        })
        .buffered(clients)
        .try_collect::<Vec<_>>()
        .await;
    hub.drain().await;
    cancel_on_drop.disarm().cancel();
    let (served, _) = tokio::join!(serving, workers.join_all());
    served??;
    Ok(ordered_digest(hashes?))
}
