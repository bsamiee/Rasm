use core::error::Error;
use core::future::ready;
use core::iter;
use core::net::Ipv4Addr;
use core::time::Duration;
use std::net::TcpListener;
use std::process::Stdio;

use bytes::Bytes;
use futures::future::join_all;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::iproduct;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use reqwest::{Client, StatusCode};
use rmcp::model::{CallToolRequestMethod, ConstString as _, object};
use serde_json::json;
use strum::{IntoStaticStr, VariantArray};
use tempfile::TempDir;
use tokio::process::{Child, Command};
use tokio::runtime::Runtime;
use tokio::time;
use url::Url;

use super::{client, echoed, post, runtime, text, tool_call};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Routing {
    Concentrated,
    Spread,
}

impl Routing {
    const fn upstreams(self) -> usize {
        match self {
            Self::Concentrated => 1,
            Self::Spread => 16,
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CALLS: [usize; 2] = [10, 1000];
const IN_FLIGHT: usize = 64;
const TEXT: usize = 1 << 10;
const STARTUP: Duration = Duration::from_secs(15);
const POLL: Duration = Duration::from_millis(20);
const ECHO: &str = "echo";

// --- [SERVICES] ------------------------------------------------------------------------

struct Relay {
    http: Client,
    calls: Vec<(Url, Bytes, String)>,
    _daemon: Child,
    _folder: TempDir,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn call(id: usize, (tag, endpoint): (usize, &Url)) -> (Url, Bytes, String) {
    let sent = text(id, TEXT);
    let request = tool_call(id.strict_cast(), ECHO, object(json!({"text": sent})));
    (
        endpoint.clone(),
        Bytes::from(request),
        format!("{tag}:{sent}"),
    )
}

async fn listening(http: &Client, origin: &Url) -> bool {
    time::sleep(POLL).await;
    http.get(origin.clone())
        .send()
        .await
        .is_ok_and(|response| response.status().is_success())
}

async fn relay(routing: Routing, count: usize) -> Result<Relay, Box<dyn Error>> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let address = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?.local_addr()?;
    let mut daemon = Command::new(env!("CARGO_BIN_FILE_MCP_MUXER"))
        .arg("--listen")
        .arg(address.to_string())
        .arg("--output-dir")
        .arg(folder.path())
        .env("HOME", folder.path())
        .env("TMPDIR", folder.path())
        .current_dir(folder.path())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()?;
    let http = client(CallToolRequestMethod::VALUE, ECHO)?;
    let origin = Url::parse(&format!("http://{address}/"))?;
    tokio::select! {
        exit = daemon.wait() => Err(Refused::from(format!("muxer exited before readiness: {}", exit?))),
        ready = time::timeout(STARTUP, stream::repeat(()).then(|()| listening(&http, &origin)).any(ready)) => ready.map(drop).or_refuse("muxer readiness"),
    }?;
    let endpoints = (0..routing.upstreams())
        .map(|tag| {
            let mut endpoint = origin.clone();
            endpoint
                .path_segments_mut()
                .map_err(|()| Refused::from("muxer origin takes path segments"))?
                .clear()
                .push(env!("CARGO_BIN_EXE_upstream-peer"))
                .push(&tag.to_string());
            Ok::<_, Box<dyn Error>>(endpoint)
        })
        .collect::<Result<Vec<_>, _>>()?;
    join_all(endpoints.iter().enumerate().map(async |(tag, endpoint)| {
        let (_, body, expected) = call(tag, (tag, endpoint));
        echoed(
            &post(&http, endpoint, &body)
                .await
                .or_refuse("warm relay call")?,
            tag.strict_cast(),
            &expected,
        )
    }))
    .await
    .into_iter()
    .try_for_each(core::convert::identity)?;
    let calls = (0..count)
        .zip(endpoints.iter().enumerate().cycle())
        .map(|(id, tagged)| call(id, tagged))
        .collect();
    Ok(Relay {
        http,
        calls,
        _daemon: daemon,
        _folder: folder,
    })
}

async fn relayed(relay: &Relay) -> reqwest::Result<Vec<(StatusCode, Bytes)>> {
    stream::iter(&relay.calls)
        .map(|(endpoint, body, _)| post(&relay.http, endpoint, body))
        .buffered(IN_FLIGHT)
        .try_collect()
        .await
}

fn tagged(
    relay: &Relay,
    relayed: &reqwest::Result<Vec<(StatusCode, Bytes)>>,
) -> Result<u64, Refused> {
    let answers = relayed.as_ref().or_refuse("relayed calls answered")?;
    Refused::equal(answers.len(), relay.calls.len(), "one answer per call")?;
    iter::zip(&relay.calls, answers)
        .zip(0..)
        .try_for_each(|(((_, _, expected), answered), id)| echoed(answered, id, expected))?;
    Ok(digest(relay.calls.iter().map(|(_, _, expected)| expected)))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    iproduct!(Routing::VARIANTS, CALLS).map(|(&routing, calls)| {
        Case::awaited(
            runtime,
            Id::new(
                "muxer-relay",
                routing.into(),
                Size::new(calls.strict_cast(), "calls"),
            ),
            Throughput::Elements(calls.strict_cast()),
            move |runtime: &Runtime| must(runtime.block_on(relay(routing, calls))),
            relayed,
            tagged,
        )
        .pooled()
        .measured_for(Duration::from_secs(20))
    })
}
