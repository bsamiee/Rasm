use core::future::ready;
use core::net::{Ipv4Addr, SocketAddr};
use core::panic::AssertUnwindSafe;
use core::time::Duration;
use std::collections::BTreeMap;
use std::path::Path;
use std::process::Stdio;
use std::{io, panic};

use backon::{ConstantBuilder, Retryable as _};
use camino::{FromPathBufError, Utf8PathBuf};
use futures::{FutureExt as _, TryStreamExt as _};
use opentelemetry_semantic_conventions::attribute::SERVER_PORT;
use rasm_cli::process::Group;
use rasm_testing::process::isolated;
use rasm_testing::scope::{Scope, scoped};
use rmcp::model::ProtocolVersion;
use rmcp::service::ClientLifecycleMode;
use rmcp::transport::streamable_http_client::StreamableHttpClientTransportConfig;
use serde::Deserialize;
use serde_json::Value;
use tokio::io::{AsyncBufReadExt as _, BufReader, copy_buf, sink};
use tokio::time;
use tokio_stream::wrappers::LinesStream;
use url::Url;
use validated::Validated;

use super::errors::TestError;
use super::session::Session;

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
struct Event {
    body: Option<String>,
    #[serde(default)]
    attributes: BTreeMap<String, Value>,
}

impl Event {
    fn port(line: &str) -> Result<Option<u16>, TestError> {
        let mut input = serde_json::Deserializer::from_str(line);
        let event: Self = serde_path_to_error::deserialize(&mut input)?;
        input.end().map_err(io::Error::from)?;
        match &event.body {
            Some(deref!("listening")) => {
                let port = event.attributes.get(SERVER_PORT).ok_or_else(|| io::Error::other("listening event has no bound port"))?;
                Ok(Some(serde_path_to_error::deserialize(port)?))
            }
            _ => Ok(None),
        }
    }
}

#[derive(Debug, Deserialize)]
struct Snapshot {
    servers: Vec<Server>,
}

#[derive(Debug, Deserialize)]
pub(super) struct Server {
    pub(super) arguments: Vec<String>,
    pub(super) protocol: Option<ProtocolVersion>,
    pub(super) starts: u32,
    pub(super) failures: usize,
    pub(super) calls: usize,
}

pub(super) struct Daemon {
    client: reqwest::Client,
    origin: Url,
    pub(super) root: Utf8PathBuf,
}

impl Daemon {
    pub(super) async fn run(options: &[&str], variables: &[(&str, &str)], test: impl AsyncFnOnce(&Self) -> Result<(), TestError>) -> Result<(), Scope> {
        const GRACE: Duration = Duration::from_secs(15);
        scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| -> Result<(), TestError> {
            let root = Utf8PathBuf::try_from(fs_err::tokio::canonicalize(folder).await?).map_err(FromPathBufError::into_io_error)?;
            let requested = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
            let mut command = isolated(env!("CARGO_BIN_FILE_MCP_MUXER"), root.as_std_path())?;
            command
                .args(["--listen", &requested.to_string(), "--log-target", "stderr", "--log-level", "debug"])
                .args(options)
                .envs(variables.iter().copied())
                .stdout(Stdio::null())
                .stderr(Stdio::piped());
            let client = reqwest::Client::builder().no_proxy().connect_timeout(Duration::from_secs(2)).build()?;
            let mut child = Group::spawn(command, GRACE)?;
            let stderr = child.stderr().take().ok_or_else(|| io::Error::other("daemon started without a diagnostics stream"))?;
            let (mut stderr, mut discarded) = (BufReader::new(stderr), sink());

            let body = AssertUnwindSafe(async {
                let mut records = LinesStream::new((&mut stderr).lines()).map_err(TestError::from).try_filter_map(|line| ready(Event::port(&line)));
                let port = time::timeout(Duration::from_secs(10), records.try_next()).await??.ok_or_else(|| io::Error::other("daemon stopped reporting before binding"))?;
                let origin = Url::parse(&format!("http://{}/", SocketAddr::from((requested.ip(), port))))?;
                let daemon = Self { client, origin, root };
                tokio::select! {
                    result = time::timeout(Duration::from_secs(30), test(&daemon)) => result?,
                    drained = copy_buf(&mut stderr, &mut discarded) => {
                        drained?;
                        Err(io::Error::from(io::ErrorKind::UnexpectedEof).into())
                    }
                }
            })
            .catch_unwind();
            let outcome = tokio::select! {
                biased;
                exited = child.wait() => Ok(Err(exited.map_or_else(TestError::from, TestError::Exited))),
                result = body => result,
            };

            let shutdown = child.reap(GRACE, ready(Duration::ZERO), copy_buf(&mut stderr, &mut discarded)).await.and_then(|(status, drained)| {
                drained.transpose()?;
                Ok(status)
            });
            let shutdown = shutdown.map_err(TestError::from).and_then(|status| {
                cfg_select! {
                    unix => status.success().then_some(()).ok_or(TestError::Exited(status)),
                    windows => {
                        let _ = status;
                        Ok(())
                    }
                }
            });
            [outcome.unwrap_or_else(|panicked| panic::resume_unwind(panicked)), shutdown].into_iter().collect::<Validated<Vec<_>, _>>().ok().map(drop).map_err(TestError::from)
        })
        .await
    }

    pub(super) fn endpoint<'daemon>(
        &'daemon self,
        arguments: &[&str],
        variables: &[(&str, &str)],
    ) -> Result<impl AsyncFn(&'static str, ClientLifecycleMode) -> Result<Session, TestError> + use<'daemon>, TestError> {
        let mut url = self.origin.clone();
        url.path_segments_mut().map_err(|()| io::Error::other("server URL cannot hold path segments"))?.clear().push(env!("CARGO_BIN_EXE_mcp-fixture")).extend(arguments);
        url.query_pairs_mut().append_pair("HOME", self.root.as_str()).extend_pairs(variables);
        let transport = StreamableHttpClientTransportConfig::with_uri(url.as_str());
        Ok(async move |answer, lifecycle| Session::open(&self.client, transport.clone(), answer, lifecycle).await)
    }

    pub(super) async fn calls(&self, expected: usize) -> Result<(), TestError> {
        (async || {
            let active = self.state().await?.into_iter().map(|server| server.calls).collect::<Vec<_>>();
            match &active {
                deref!([calls]) if *calls == expected => Ok(()),
                _ => Err(TestError::Calls { expected, active }),
            }
        })
        .retry(ConstantBuilder::new().with_delay(Duration::from_millis(50)).with_max_times(200))
        .await
    }

    pub(super) async fn state(&self) -> Result<Vec<Server>, TestError> {
        Ok(self.client.get(self.origin.clone()).timeout(Duration::from_secs(2)).send().await?.error_for_status()?.json::<Snapshot>().await?.servers)
    }
}
