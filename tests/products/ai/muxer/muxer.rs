#![feature(deref_patterns)]

use core::future::ready;
use core::net::{Ipv4Addr, SocketAddr};
use core::num::ParseIntError;
use core::panic::{AssertUnwindSafe, Location};
use core::pin::{Pin, pin};
use core::time::Duration;
use core::{assert_matches, iter};
#[cfg(unix)]
use std::collections::BTreeMap;
use std::path::Path;
use std::process::Stdio;
use std::{io, panic};

use backon::{ConstantBuilder, Retryable as _};
use camino::{FromPathBufError, Utf8PathBuf};
use futures::{FutureExt as _, TryStreamExt as _, future, stream};
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::SERVER_PORT;
use rasm_testing::process::isolated;
use rasm_testing::scope::{Scope, scoped};
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, ClientCapabilities, ClientConfig, ContentBlock, ElicitRequestParams, ElicitResult, ElicitationAction, ErrorCode, ErrorData, Implementation, JsonObject,
    ProgressNotificationParam, ProtocolVersion,
};
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, ClientServiceExt as _, NotificationContext, PeerRequestOptions, RequestContext, RunningService, ServiceError};
use rmcp::transport::StreamableHttpClientTransport;
use rmcp::transport::streamable_http_client::StreamableHttpClientTransportConfig;
use rmcp::{ClientHandler, RoleClient, object};
use rstest::rstest;
use serde::Deserialize;
use serde_json::{Value, json};
#[cfg(unix)]
use sysinfo::UpdateKind;
use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System};
use tokio::io::{AsyncBufReadExt as _, BufReader, copy_buf, sink};
use tokio::process::Child;
use tokio::sync::watch;
use tokio::time;
use url::Url;
use validated::Validated;

// --- [CONSTANTS] -----------------------------------------------------------------------

const POLLED: ConstantBuilder = ConstantBuilder::new().with_delay(Duration::from_millis(50)).with_max_times(200);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
struct Snapshot {
    servers: Vec<Server>,
}

#[derive(Debug, Deserialize)]
struct Server {
    arguments: Vec<String>,
    protocol: Option<ProtocolVersion>,
    starts: u32,
    failures: usize,
    calls: usize,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
enum TestError {
    Io(io::Error),
    Reqwest(reqwest::Error),
    Json(serde_json::Error),
    Url(url::ParseError),
    Service(ServiceError),
    Initialize(Box<ClientInitializeError>),
    ParsePid(ParseIntError),
    Elapsed(time::error::Elapsed),
    Watch(watch::error::RecvError),
    Sysinfo(sysinfo::Error),
    #[cfg(unix)]
    Errno(nix::errno::Errno),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
    #[display("multiple failures: {_0:?}")]
    Many(#[error(not(source))] NEVec<Self>),
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone, Default)]
struct Agent {
    marker: &'static str,
    progress: watch::Sender<f64>,
}

impl ClientHandler for Agent {
    fn get_info(&self) -> ClientConfig { ClientConfig::new(ClientCapabilities::builder().enable_elicitation().build(), Implementation::new("agent", "0.0.0")) }

    fn create_elicitation(&self, _: ElicitRequestParams, _: RequestContext<RoleClient>) -> impl Future<Output = Result<ElicitResult, ErrorData>> + Send + '_ {
        ready(Ok(ElicitResult::new(ElicitationAction::Accept).with_content(json!({ "answer": self.marker }))))
    }

    fn on_progress(&self, params: ProgressNotificationParam, _: NotificationContext<RoleClient>) -> impl Future<Output = ()> + Send + '_ {
        self.progress.send_replace(params.progress);
        ready(())
    }
}

impl Agent {
    async fn reported(&self, progress: f64) -> Result<(), TestError> {
        drop(time::timeout(Duration::from_secs(5), self.progress.subscribe().wait_for(|&held| held >= progress)).await??);
        Ok(())
    }
}

struct Session(RunningService<RoleClient, Agent>);

impl Session {
    async fn called(&self, tool: &'static str, arguments: JsonObject) -> Result<String, ServiceError> {
        let answered = self.0.call_tool(CallToolRequestParams::new(tool).with_arguments(arguments)).await?;
        let text: String = answered.content.iter().filter_map(ContentBlock::as_text).map(|block| block.text.as_str()).collect();
        assert_ne!(answered.is_error, Some(true), "{tool}: {text}");
        Ok(text)
    }

    async fn server(&self) -> Result<Pid, TestError> { self.called("whoami", JsonObject::new()).await?.parse().map_err(TestError::from) }
}

struct Daemon {
    client: reqwest::Client,
    origin: Url,
    root: Utf8PathBuf,
}

impl Daemon {
    async fn run(options: &[&str], variables: &[(&str, &str)], test: impl AsyncFnOnce(&Self, &mut Child) -> Result<(), TestError>) -> Result<(), Scope> {
        async fn stop(mut child: Child) -> Result<(), TestError> {
            cfg_select! {
                unix => {
                    let signaled = child.id().map(|id| nix::sys::signal::kill(nix::unistd::Pid::from_raw(id.cast_signed()), nix::sys::signal::Signal::SIGTERM)).transpose();
                    match signaled {
                        Ok(_) | Err(nix::errno::Errno::ESRCH) => Ok(()),
                        Err(error) => Err(error),
                    }?;
                    match time::timeout(Duration::from_secs(15), child.wait()).await {
                        Ok(stopped) => stopped.map(|_| ()).map_err(TestError::from),
                        Err(elapsed) => {
                            child.kill().await?;
                            Err(elapsed.into())
                        }
                    }
                }
                _ => Ok(child.kill().await?),
            }
        }
        scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| -> Result<(), TestError> {
            let root = Utf8PathBuf::try_from(fs_err::tokio::canonicalize(folder).await?).map_err(FromPathBufError::into_io_error)?;
            let requested = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
            let mut child = isolated(env!("CARGO_BIN_FILE_MCP_MUXER"), root.as_std_path())
                .args(["--listen", &requested.to_string(), "--log-target", "stderr", "--log-level", "debug"])
                .args(options)
                .envs(variables.iter().copied())
                .stdout(Stdio::null())
                .stderr(Stdio::piped())
                .spawn()?;
            let (mut stderr, mut discarded) = (BufReader::new(child.stderr.take().ok_or(Location::caller())?), sink());
            let outcome = AssertUnwindSafe(async {
                let mut lines = (&mut stderr).lines();
                let mut listening = stream::poll_fn(|context| Pin::new(&mut lines).poll_next_line(context).map(Result::transpose))
                    .map_err(TestError::from)
                    .and_then(|line| ready(serde_json::from_str::<Value>(&line).map_err(TestError::from)))
                    .try_filter(|record| ready(record["body"] == "listening"));
                let bound = time::timeout(Duration::from_secs(10), listening.try_next()).await??.ok_or(Location::caller())?;
                let port = u16::deserialize(&bound["attributes"][SERVER_PORT])?;
                let origin = Url::parse(&format!("http://{}/", SocketAddr::from((requested.ip(), port))))?;
                let daemon = Self { client: reqwest::Client::builder().no_proxy().connect_timeout(Duration::from_secs(2)).build()?, origin, root };
                tokio::select! {
                    outcome = test(&daemon, &mut child) => outcome,
                    drained = copy_buf(&mut stderr, &mut discarded) => {
                        drained?;
                        Err(io::Error::from(io::ErrorKind::UnexpectedEof).into())
                    }
                }
            })
            .catch_unwind()
            .await;
            let mut stopping = pin!(stop(child));
            let shutdown = tokio::select! {
                stopped = &mut stopping => stopped,
                _ = copy_buf(&mut stderr, &mut discarded) => stopping.await,
            };
            outcome.unwrap_or_else(|panicked| panic::resume_unwind(panicked))?;
            shutdown
        })
        .await
    }

    async fn state(&self) -> Result<Vec<Server>, TestError> {
        Ok(self.client.get(self.origin.clone()).timeout(Duration::from_secs(2)).send().await?.error_for_status()?.json::<Snapshot>().await?.servers)
    }

    async fn calls(&self, expected: usize) -> Result<(), TestError> {
        (async || matches!(&self.state().await?, [server] if server.calls == expected).ok_or(TestError::Missing(Location::caller()))).retry(POLLED).await
    }

    async fn opened(&self, agent: Agent, arguments: &[&str], variables: &[(&str, &str)], lifecycle: ClientLifecycleMode) -> Result<Session, TestError> {
        let mut url = self.origin.clone();
        url.path_segments_mut().map_err(|()| TestError::Missing(Location::caller()))?.clear().push(env!("CARGO_BIN_EXE_mcp-fixture")).extend(arguments);
        url.query_pairs_mut().append_pair("HOME", self.root.as_str()).extend_pairs(variables);
        let transport = StreamableHttpClientTransport::with_client(self.client.clone(), StreamableHttpClientTransportConfig::with_uri(url.as_str()));
        agent.serve_with_lifecycle(transport, lifecycle).await.map(Session).map_err(|error| TestError::Initialize(Box::new(error)))
    }

    async fn session(&self, agent: Agent, variables: &[(&str, &str)]) -> Result<Session, TestError> { self.opened(agent, &[], variables, ClientLifecycleMode::Initialize).await }

    async fn refused(&self) -> Result<(ErrorCode, Value), TestError> {
        match self.opened(Agent::default(), &["--fail-start"], &[], ClientLifecycleMode::Initialize).await {
            Ok(_) => Err(TestError::Missing(Location::caller())),
            Err(TestError::Initialize(ClientInitializeError::JsonRpcError(ErrorData { code, data: Some(data), .. }))) => Ok((code, data)),
            Err(unexpected) => Err(unexpected),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread")]
async fn racing_sessions_share_one_server_per_declared_key() -> Result<(), Scope> {
    Daemon::run(&[], &[], async |daemon, _| {
        let raced = future::join_all(iter::repeat_with(|| daemon.session(Agent::default(), &[])).take(8)).await.into_iter().collect::<Validated<Vec<_>, _>>().ok()?;
        let shared = future::join_all(raced.iter().map(Session::server)).await.into_iter().collect::<Validated<Vec<_>, _>>().ok()?;
        assert!(shared.iter().all_equal(), "eight sessions opened at once reach one server process: {shared:?}");
        assert_matches!(daemon.state().await?.as_slice(), [Server { starts: 1, .. }], "the shared server starts once");
        let (one, two) = (daemon.session(Agent::default(), &[("FIXTURE_TAG", "one")]).await?, daemon.session(Agent::default(), &[("FIXTURE_TAG", "two")]).await?);
        let keyed = [shared[0], one.server().await?, two.server().await?];
        assert!(keyed.iter().all_unique(), "a declared value is part of the key, so differing values never share: {keyed:?}");
        Ok(())
    })
    .await
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn server_starts_with_the_login_environment_under_declared_values() -> Result<(), Scope> {
    const DAEMON: [(&str, &str); 4] = [("FIXTURE_TAG", "held"), ("TRACEPARENT", "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"), ("SHELL", "/fixture/shell"), ("LOGNAME", "fixture")];
    Daemon::run(&[], &DAEMON, async |daemon, _| {
        let account = nix::unistd::User::from_uid(nix::unistd::Uid::effective())?.ok_or(Location::caller())?;
        let server = daemon.session(Agent::default(), &[("DECLARED", "stated")]).await?.server().await?;
        let mut seen = System::new()?;
        seen.refresh_processes_specifics(ProcessesToUpdate::Some(&[server]), true, ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_environ(UpdateKind::Always));
        let process = seen.process(server).ok_or(Location::caller())?;
        let environment = BTreeMap::from_iter(process.environ().iter().filter_map(|entry| entry.to_str()?.split_once('=')));
        let held = |name: &str| environment.get(name).copied().map(Path::new);
        assert_eq!([held("FIXTURE_TAG"), held("TRACEPARENT")], [None, None], "the daemon's own variables stay out");
        assert_eq!([held("SHELL"), held("LOGNAME")], [Some(account.shell.as_path()), Some(Path::new(&account.name))], "the account's login values replace the daemon's");
        assert_eq!([held("PWD"), process.cwd()], [Some(daemon.root.as_std_path()); 2], "the login shell runs in the server's directory");
        assert_eq!([held("HOME"), held("DECLARED")], [Some(daemon.root.as_std_path()), Some(Path::new("stated"))], "declared values stand over login values");
        Ok(())
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn failed_start_reports_its_cause_and_backs_off() -> Result<(), Scope> {
    Daemon::run(&[], &[], async |daemon, _| {
        let (code, data) = daemon.refused().await?;
        assert_eq!((code, &data["_tag"], &data["next"]), (ErrorCode::INTERNAL_ERROR, &json!("Down"), &json!("retry")), "an unsent call is told to retry: {data}");
        let cause = data["cause"].to_string();
        assert!(cause.contains("exit status: 7") && cause.contains("fixture refuses to start"), "the refusal states the exit status and stderr: {cause}");
        assert_eq!(daemon.refused().await?, (code, data), "inside the backoff window the caller gets the stored cause");
        assert_matches!(daemon.state().await?.as_slice(), [Server { starts: 1, failures: 1, .. }], "a request inside the backoff window starts no process");
        Ok(())
    })
    .await
}

#[rstest]
#[case::current_protocol([].as_slice(), ProtocolVersion::LATEST, Ok("new".to_owned()))]
#[case::legacy_protocol(["--speaks", "legacy"].as_slice(), ProtocolVersion::LATEST_WITH_INITIALIZE, Err(ErrorCode::METHOD_NOT_FOUND))]
#[tokio::test(flavor = "multi_thread")]
async fn sessions_of_either_lifecycle_reach_servers_of_either_lifecycle(
    #[case] arguments: &[&str],
    #[case] protocol: ProtocolVersion,
    #[case] answered: Result<String, ErrorCode>,
) -> Result<(), Scope> {
    Daemon::run(&[], &[], async |daemon, _| {
        let modern = ClientLifecycleMode::Auto { preferred_versions: vec![ProtocolVersion::LATEST], legacy_version: None };
        let old = Agent { marker: "old", ..Agent::default() };
        let legacy = daemon.opened(old.clone(), arguments, &[], ClientLifecycleMode::Initialize).await?;
        let current = daemon.opened(Agent { marker: "new", ..Agent::default() }, arguments, &[], modern).await?;
        assert_eq!(legacy.server().await?, current.server().await?, "{protocol} server: sessions of both lifecycles share one process");
        assert_eq!(legacy.called("ask", object!({ "question": "who" })).await?, "old", "{protocol} server: the initialize session answers its own question");
        let asked = match current.called("ask", object!({ "question": "who" })).await {
            Ok(answer) => Ok(Ok(answer)),
            Err(ServiceError::McpError(refused)) => Ok(Err(refused.code)),
            Err(failed) => Err(failed),
        }?;
        assert_eq!(asked, answered, "{protocol} server: the discover session answers an input-required result, and a server request finds no session to ask");
        drop(legacy.called("slow", object!({ "millis": 100, "steps": 2 })).await?);
        old.reported(2.0).await?;
        let spoken = daemon.state().await?.into_iter().filter(|served| served.arguments == arguments).map(|served| served.protocol).collect_vec();
        assert_eq!(spoken, [Some(protocol)], "the state report names the protocol the server speaks");
        Ok(())
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn server_requests_progress_and_cancellation_reach_the_calling_session() -> Result<(), Scope> {
    Daemon::run(&[], &[], async |daemon, _| {
        let (left, right) = (Agent { marker: "left", ..Agent::default() }, Agent { marker: "right", ..Agent::default() });
        let (one, two) = (daemon.session(left.clone(), &[]).await?, daemon.session(right.clone(), &[]).await?);
        let answers = [one.called("ask", object!({ "question": "who" })).await?, two.called("ask", object!({ "question": "who" })).await?];
        assert_eq!(answers, ["left", "right"], "a question reaches the session whose call is open");
        drop(one.called("slow", object!({ "millis": 200, "steps": 4 })).await?);
        left.reported(4.0).await?;
        assert!(*right.progress.borrow() < 1.0, "progress reaches the calling session alone");
        let slow = CallToolRequest::new(CallToolRequestParams::new("slow").with_arguments(object!({ "millis": 60_000, "steps": 1 })));
        let open = two.0.send_cancellable_request(slow.into(), PeerRequestOptions::no_options()).await?;
        daemon.calls(1).await?;
        open.cancel(None).await?;
        daemon.calls(0).await?;
        assert_eq!(two.called("echo", object!({ "text": "after" })).await?, "after", "the cancelling session stays usable");
        Ok(())
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn idle_server_that_ignores_end_of_input_ends_on_the_terminate_signal() -> Result<(), Scope> {
    Daemon::run(&["--idle", "1s"], &[], async |daemon, child| {
        let server = daemon.opened(Agent::default(), &["--linger", "1m"], &[], ClientLifecycleMode::Initialize).await?.server().await?;
        let mut seen = System::new()?;
        (|| ready((seen.refresh_processes_specifics(ProcessesToUpdate::Some(&[server]), true, ProcessRefreshKind::nothing()) == 0).ok_or(TestError::Missing(Location::caller()))))
            .retry(POLLED)
            .await?;
        assert_matches!(child.try_wait()?, None, "the daemon stays");
        Ok(())
    })
    .await
}
