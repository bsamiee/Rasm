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
use reqwest::Client;
use rmcp::model::{CallToolRequestMethod, ConstString as _, object};
use serde_json::json;
use strum::{IntoStaticStr, VariantArray};
use tempfile::TempDir;
use tokio::process::{Child, Command};
use tokio::runtime::Runtime;
use tokio::time;
use url::Url;
use validated::Validated;

use super::{client, echoed, post, runtime, text, tool_call};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Routing {
    Concentrated,
    Spread,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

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
    let sent = text(id, 1 << 10);
    let request = tool_call(id.strict_cast(), ECHO, object(json!({"text": sent})));
    (endpoint.clone(), Bytes::from(request), format!("{tag}:{sent}"))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    iproduct!(Routing::VARIANTS, [10_usize, 1_000]).map(|(&routing, count)| {
        Case::awaited(
            runtime,
            Id::new("muxer-relay", routing.into(), Size::new(count.strict_cast(), "calls")),
            Throughput::Elements(count.strict_cast()),
            move |runtime: &Runtime| {
                must(runtime.block_on(async move {
                    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).or_refuse("create muxer fixture directory")?;
                    let address = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).and_then(|listener| listener.local_addr()).or_refuse("reserve muxer loopback address")?;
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
                        .spawn()
                        .or_refuse("start muxer fixture")?;
                    let http = client(CallToolRequestMethod::VALUE, ECHO);
                    let origin = Url::parse(&format!("http://{address}/")).or_refuse("parse muxer origin")?;
                    let accepting = stream::repeat(())
                        .then(async |()| {
                            time::sleep(Duration::from_millis(20)).await;
                            http.get(origin.clone()).send().await.is_ok_and(|response| response.status().is_success())
                        })
                        .any(ready);
                    tokio::select! {
                        exit = daemon.wait() => Err(Refused::from(format!("muxer exited before readiness: {}", exit.or_refuse("reap muxer fixture")?))),
                        ready = time::timeout(Duration::from_secs(15), accepting) => ready.map(drop).or_refuse("muxer readiness"),
                    }?;
                    let upstreams = match routing {
                        Routing::Concentrated => 1,
                        Routing::Spread => 16,
                    };
                    let endpoints = (0..upstreams)
                        .map(|tag| {
                            let mut endpoint = origin.clone();
                            endpoint.path_segments_mut().map_err(|()| Refused::from("muxer origin takes path segments"))?.clear().push(env!("CARGO_BIN_EXE_upstream-peer")).push(&tag.to_string());
                            Ok(endpoint)
                        })
                        .collect::<Result<Vec<_>, Refused>>()?;
                    join_all(endpoints.iter().enumerate().map(async |(tag, endpoint)| {
                        let (_, body, expected) = call(tag, (tag, endpoint));
                        echoed(&post(&http, endpoint, &body).await.or_refuse("warm relay call")?, tag.strict_cast(), &expected)
                    }))
                    .await
                    .into_iter()
                    .collect::<Validated<(), _>>()
                    .ok()
                    .map_err(|errors| Refused::joined("warm relay calls", errors))?;
                    let calls = (0..count).zip(endpoints.iter().enumerate().cycle()).map(|(id, tagged)| call(id, tagged)).collect();
                    Ok::<_, Refused>(Relay { http, calls, _daemon: daemon, _folder: folder })
                }))
            },
            async |relay| stream::iter(&relay.calls).map(|(endpoint, body, _)| post(&relay.http, endpoint, body)).buffered(64).try_collect::<Vec<_>>().await,
            |relay, relayed| {
                let answers = relayed.as_ref().or_refuse("relayed calls answered")?;
                Refused::equal(answers.len(), relay.calls.len(), "one answer per call")?;
                iter::zip(&relay.calls, answers).zip(0..).try_for_each(|(((_, _, expected), answered), id)| echoed(answered, id, expected))?;
                Ok(digest(relay.calls.iter().map(|(_, _, expected)| expected)))
            },
        )
        .pooled()
        .measured_for(Duration::from_secs(20))
    })
}
