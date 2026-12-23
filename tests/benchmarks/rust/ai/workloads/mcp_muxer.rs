use core::fmt::NumBuffer;
use core::future::ready;
use core::iter;
use core::net::{Ipv4Addr, SocketAddr};
use core::time::Duration;
use std::collections::BTreeMap;
use std::io;
use std::process::Stdio;
use std::sync::Arc;
use std::thread::{self, JoinHandle};

use futures::future::join_all;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::{Itertools as _, iproduct};
#[cfg(unix)]
use nix::sys::signal::{Signal, kill};
#[cfg(unix)]
use nix::unistd::Pid;
use opentelemetry_semantic_conventions::attribute::SERVER_PORT;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, decoded, digest};
use reqwest::Client;
use serde::Deserialize;
use serde_json::Value;
use strum::{IntoStaticStr, VariantArray};
use tempfile::TempDir;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::process::{Child, Command};
use tokio::sync::oneshot;
use tokio::time::timeout;
use tokio_stream::wrappers::LinesStream;
use url::Url;
use validated::Validated;

use super::{Call, Request, fixture, runtime, text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Routing {
    Concentrated,
    Spread,
}

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [PROCESS_SUPERVISION]

struct Daemon {
    stop: Option<oneshot::Sender<()>>,
    thread: Option<JoinHandle<()>>,
}

impl Daemon {
    async fn start() -> Result<(Self, Url), Refused> {
        let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).or_refuse("create muxer fixture directory")?;
        let mut command = fixture(env!("CARGO_BIN_FILE_MCP_MUXER"), &folder).or_refuse("configure muxer fixture")?;
        let address = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
        command.args(["--listen", &address.to_string(), "--log-target", "stderr"]).stdout(Stdio::null()).stderr(Stdio::piped());
        let (started, bound) = oneshot::channel();
        let (stop, stopping) = oneshot::channel();
        let engine = runtime().or_refuse("create muxer supervisor runtime")?;
        let thread = thread::Builder::new()
            .spawn(move || {
                let _folder = folder;
                engine.block_on(supervise(command, address, started, stopping))
            })
            .or_refuse("start muxer supervisor thread")?;
        let daemon = Self { stop: Some(stop), thread: Some(thread) };
        let bound = bound.await.or_refuse("muxer supervisor reports readiness")??;
        let origin = Url::parse(&format!("http://{bound}/")).or_refuse("parse muxer origin")?;
        Ok((daemon, origin))
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        drop(self.stop.take());
        self.thread.take().into_iter().for_each(|thread| drop(thread.join()));
    }
}

async fn supervise(mut command: Command, address: SocketAddr, started: oneshot::Sender<Result<SocketAddr, Refused>>, mut stopping: oneshot::Receiver<()>) {
    let launched = command.spawn().or_refuse("start muxer fixture").and_then(|mut child| {
        let stderr = child.stderr.take().or_refuse("muxer stderr piped")?;
        Ok((child, LinesStream::new(BufReader::new(stderr).lines())))
    });
    match launched {
        Ok((mut child, mut logs)) => {
            let port = tokio::select! {
                result = timeout(Duration::from_secs(15), listening(&mut logs)) => result.or_refuse("muxer readiness deadline").flatten(),
                result = child.wait() => Err(match result {
                    Ok(status) => Refused::from(format!("muxer exited before readiness: {status}")),
                    Err(error) => Refused::from(format!("wait for muxer readiness: {error}")),
                }),
                _ = &mut stopping => Err("muxer fixture was cancelled".into()),
            };
            let reported = port.map(|port| SocketAddr::from((address.ip(), port)));
            let wait = reported.is_ok().then_some(stopping);
            drop(started.send(reported));
            drop(tokio::join!(stop_daemon(&mut child, wait), logs.try_for_each(|_| ready(Ok(())))));
        }
        Err(error) => drop(started.send(Err(error))),
    }
}

async fn listening(logs: &mut LinesStream<BufReader<tokio::process::ChildStderr>>) -> Result<u16, Refused> {
    #[derive(Deserialize)]
    struct Event {
        body: Option<String>,
        #[serde(default)]
        attributes: BTreeMap<String, Value>,
    }
    let port = |line: String| {
        let event: Event = decoded(line.as_bytes(), "muxer log is JSON")?;
        match &event.body {
            Some(deref!("listening")) => {
                let value = event.attributes.get(SERVER_PORT).or_refuse("muxer reports a bound port")?;
                serde_path_to_error::deserialize::<_, u16>(value).or_refuse("muxer port is numeric").map(Some)
            }
            _ => Ok(None),
        }
    };
    logs.map_err(|source| Refused::from(format!("muxer log: {source}"))).try_filter_map(|line| ready(port(line))).try_next().await?.or_refuse("muxer reports its listening address")
}

async fn stop_daemon(child: &mut Child, wait: Option<oneshot::Receiver<()>>) -> io::Result<()> {
    let stopped = async |signal| {
        tokio::select! {
            _ = signal => (),
            _ = child.wait() => (),
        }
    };
    futures::future::OptionFuture::from(wait.map(stopped)).await;
    cfg_select! {
        unix => match child.id().map(|id| kill(Pid::from_raw(id.cast_signed()), Signal::SIGTERM)).transpose() {
            Ok(_) | Err(nix::errno::Errno::ESRCH) => match timeout(Duration::from_secs(12), child.wait()).await {
                Ok(result) => result.map(drop),
                Err(_) => child.kill().await,
            },
            Err(_) => child.kill().await,
        },
        _ => child.kill().await,
    }
}

// --- [REQUEST_BATCHES]

struct Relay {
    http: Client,
    endpoints: Vec<Url>,
    calls: Vec<(usize, Call)>,
    _daemon: Daemon,
}

impl Relay {
    async fn new(routing: Routing, count: usize) -> Result<Self, Refused> {
        let (daemon, origin) = Daemon::start().await?;
        let request = Request::ToolCall;
        let http = request.client();
        let upstreams: usize = match routing {
            Routing::Concentrated => 1,
            Routing::Spread => 16,
        };
        let endpoints = (0..upstreams)
            .map(|tag| {
                let mut url = origin.clone();
                url.path_segments_mut().ok().or_refuse("muxer origin takes path segments")?.clear().push(env!("CARGO_BIN_EXE_upstream-peer")).push(tag.format_into(&mut NumBuffer::new()));
                Ok(url)
            })
            .collect::<Result<Vec<_>, Refused>>()?;
        let mut calls = Vec::from_fn(count.max(upstreams), |id| {
            let route = id % upstreams;
            let sent = text(id);
            (route, request.call(id, &sent, Arc::from(format!("{route}:{sent}"))))
        });
        join_all(calls.iter().take(upstreams).map(async |(route, call)| request.answered(call, &call.send(&http, &endpoints[*route]).await.or_refuse("warm relay call")?)))
            .await
            .into_iter()
            .collect::<Validated<(), _>>()
            .ok()
            .map_err(Refused::joining("warm relay calls"))?;
        calls.truncate(count);
        Ok(Self { http, endpoints, calls, _daemon: daemon })
    }
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::awaited(
        runtime,
        iproduct!(Routing::VARIANTS, [10_usize, 1_000]),
        |(&routing, count)| Id::new("muxer-relay", routing.into(), Size::new(count.strict_cast(), "calls")),
        async |(&routing, count)| Relay::new(routing, count).await,
        async |relay: &Relay| stream::iter(&relay.calls).map(|(endpoint, call)| call.send(&relay.http, &relay.endpoints[*endpoint])).buffered(64).try_collect::<Vec<_>>().await,
        |relay, relayed| {
            let answers = relayed.as_ref().or_refuse("relayed calls answered")?;
            Refused::equal(answers.len(), relay.calls.len(), "one answer per call")?;
            iter::zip(&relay.calls, answers).map(|((_, call), reply)| Request::ToolCall.answered(call, reply).map(|()| &*call.expected)).process_results(|values| digest(values))
        },
    )
}
