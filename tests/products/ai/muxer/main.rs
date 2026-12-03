use core::future::ready;
use core::iter;
use core::net::Ipv4Addr;
use core::panic::AssertUnwindSafe;
use core::time::Duration;
use std::net::TcpListener;
use std::panic;
use std::path::{Path, PathBuf};
use std::process::Stdio;

use backon::{ConstantBuilder, Retryable as _};
use claims::{assert_err, assert_ok, assert_some};
use futures::{FutureExt as _, future};
use itertools::Itertools as _;
use rasm_testing::{Failure, Folder};
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResult, ClientCapabilities, ClientConfig, ClientRequest, ElicitRequestParams, ElicitResult, ElicitationAction, ErrorCode, ErrorData,
    Implementation, JsonObject, ProgressNotificationParam, ProtocolVersion,
};
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, ClientServiceExt as _, NotificationContext, PeerRequestOptions, RequestContext, RunningService, ServiceError};
use rmcp::transport::StreamableHttpClientTransport;
use rmcp::{ClientHandler, RoleClient, object};
use serde_json::{Value, json};
use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, Signal, System, UpdateKind};
use tokio::process::{Child, Command};
use tokio::sync::watch;
use tokio::{task, time};
use url::Url;

// --- [CONSTANTS] -----------------------------------------------------------------------

const POLLED: ConstantBuilder = ConstantBuilder::new().with_delay(Duration::from_millis(50)).with_max_times(200);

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

struct Session(RunningService<RoleClient, Agent>);

impl Session {
    async fn called(&self, tool: &'static str, arguments: JsonObject) -> Result<String, ServiceError> {
        let answered: CallToolResult = self.0.call_tool(CallToolRequestParams::new(tool).with_arguments(arguments)).await?;
        Ok(answered.content.iter().filter_map(|block| block.as_text()).map(|block| block.text.as_str()).collect())
    }

    async fn server(&self) -> u32 { assert_ok!(assert_ok!(self.called("whoami", object!({})).await).parse()) }
}

struct Daemon {
    process: Child,
    origin: Url,
    root: PathBuf,
}

impl Daemon {
    async fn started(root: &Path, options: &[&str], variables: &[(&str, &str)]) -> Self {
        let address = assert_ok!(assert_ok!(TcpListener::bind((Ipv4Addr::LOCALHOST, 0))).local_addr());
        let mut command = Command::new(env!("CARGO_BIN_FILE_MCP_MUXER"));
        command.args(["--listen", &address.to_string(), "--log-target", "file", "--log-level", "debug", "--output-dir"]).arg(root.join("logs")).args(options);
        command.envs(variables.iter().copied()).env("HOME", root).current_dir(root).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        let daemon = Self { process: assert_ok!(command.spawn()), origin: assert_ok!(Url::parse(&format!("http://{address}/"))), root: root.to_owned() };
        assert_ok!((async || daemon.state().await).retry(POLLED).await, "the daemon answers");
        daemon
    }

    async fn state(&self) -> Result<Vec<Value>, reqwest::Error> {
        let mut answered = reqwest::get(self.origin.clone()).await?.error_for_status()?.json::<Value>().await?;
        Ok(assert_some!(answered["servers"].as_array_mut()).drain(..).collect())
    }

    async fn calls(&self, expected: u64) {
        let polled = async || Some(assert_ok!(self.state().await)).filter(|held| held.iter().any(|served| served["calls"] != expected)).map_or(Ok(()), Err);
        assert_ok!(polled.retry(POLLED).await, "the server holds {expected} calls");
    }

    async fn opened(&self, agent: Agent, arguments: &[&str], variables: &[(&str, &str)], lifecycle: ClientLifecycleMode) -> Result<Session, Box<ClientInitializeError>> {
        let mut url = self.origin.clone();
        assert_ok!(url.path_segments_mut()).clear().push(env!("CARGO_BIN_EXE_mcp-fixture")).extend(arguments);
        url.query_pairs_mut().append_pair("HOME", &self.root.display().to_string()).extend_pairs(variables);
        agent.serve_with_lifecycle(StreamableHttpClientTransport::from_uri(url.as_str()), lifecycle).await.map(Session).map_err(Box::new)
    }

    async fn session(&self, agent: Agent, variables: &[(&str, &str)]) -> Session { assert_ok!(self.opened(agent, &[], variables, ClientLifecycleMode::Initialize).await) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn scoped(test: impl AsyncFnOnce(&Path)) -> Result<(), Failure> {
    Folder::scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Folder| {
        let root = assert_ok!(fs_err::tokio::canonicalize(folder.path()).await);
        let outcome = AssertUnwindSafe(test(&root)).catch_unwind().await;
        let ended = move || {
            let mut system = assert_ok!(System::new());
            system.refresh_processes_specifics(ProcessesToUpdate::All, true, ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always));
            let inside = system.processes().values().filter(|process| process.cwd() == Some(&root)).filter(|process| process.kill_with(Signal::Term) == Some(true)).collect_vec();
            inside.into_iter().filter_map(sysinfo::Process::wait).count()
        };
        assert_ok!(task::spawn_blocking(ended).await);
        outcome.unwrap_or_else(|panicked| panic::resume_unwind(panicked));
    })
    .await
}

async fn reported(agent: &Agent, progress: f64) {
    let mut seen = agent.progress.subscribe();
    assert_ok!(assert_ok!(time::timeout(Duration::from_secs(5), seen.wait_for(|held| *held >= progress)).await, "progress {progress} reaches the calling session"));
}

fn system(pid: u32) -> System {
    let mut system = assert_ok!(System::new());
    system.refresh_processes_specifics(ProcessesToUpdate::Some(&[Pid::from_u32(pid)]), true, ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_environ(UpdateKind::Always));
    system
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread")]
async fn racing_sessions_share_one_server_per_declared_key() -> Result<(), Failure> {
    scoped(async |root| {
        let daemon = Daemon::started(root, &[], &[]).await;
        let raced = future::join_all(iter::repeat_with(|| daemon.session(Agent::default(), &[])).take(8)).await;
        let shared = future::join_all(raced.iter().map(Session::server)).await.into_iter().unique().collect_vec();
        assert_eq!(shared.len(), 1, "eight sessions opened at once reach one server process: {shared:?}");
        assert_eq!(assert_ok!(daemon.state().await).iter().map(|served| &served["starts"]).collect_vec(), [1], "the shared server starts once");
        let (one, two) = (daemon.session(Agent::default(), &[("FIXTURE_TAG", "one")]).await, daemon.session(Agent::default(), &[("FIXTURE_TAG", "two")]).await);
        let keyed = [shared[0], one.server().await, two.server().await];
        assert!(keyed.iter().all_unique(), "a declared value is part of the key, so differing values never share: {keyed:?}");
    })
    .await
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn server_starts_with_the_login_environment_under_declared_values() -> Result<(), Failure> {
    const DAEMON: [(&str, &str); 4] = [("FIXTURE_TAG", "held"), ("TRACEPARENT", "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"), ("SHELL", "/fixture/shell"), ("LOGNAME", "fixture")];
    scoped(async |root| {
        let account = assert_some!(assert_ok!(nix::unistd::User::from_uid(nix::unistd::Uid::effective())));
        let daemon = Daemon::started(root, &[], &DAEMON).await;
        let server = daemon.session(Agent::default(), &[("DECLARED", "stated")]).await.server().await;
        let seen = system(server);
        let process = assert_some!(seen.process(Pid::from_u32(server)));
        let held = |name: &str| process.environ().iter().find_map(|entry| entry.to_str()?.split_once('=').filter(|(key, _)| *key == name).map(|(_, value)| PathBuf::from(value)));
        assert_eq!([held("FIXTURE_TAG"), held("TRACEPARENT")], [None, None], "the daemon's own variables stay out");
        assert_eq!([held("SHELL"), held("LOGNAME")], [Some(account.shell), Some(account.name.into())], "the account's login values replace the daemon's");
        assert_eq!([held("PWD"), process.cwd().map(Path::to_path_buf)], [Some(root.to_owned()), Some(root.to_owned())], "the login shell runs in the server's directory");
        assert_eq!([held("HOME"), held("DECLARED")], [Some(root.to_owned()), Some("stated".into())], "declared values stand over login values");
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn failed_start_reports_its_cause_and_backs_off() -> Result<(), Failure> {
    scoped(async |root| {
        let daemon = Daemon::started(root, &[], &[]).await;
        let refused = async || {
            let error = assert_err!(daemon.opened(Agent::default(), &["--fail-start"], &[], ClientLifecycleMode::Initialize).await.map(drop));
            match *error {
                ClientInitializeError::JsonRpcError(refused) => Some((refused.code, assert_some!(refused.data))),
                _ => None,
            }
        };
        let (code, data) = assert_some!(refused().await);
        assert_eq!((code, &data["sent"], &data["next"]), (ErrorCode::INTERNAL_ERROR, &json!(false), &json!("retry")), "an unsent call is told to retry: {data}");
        let cause = data["cause"].to_string();
        assert!(cause.contains("exit status: 7") && cause.contains("fixture refuses to start"), "the refusal states the exit status and stderr: {cause}");
        assert_eq!(refused().await, Some((code, data)), "inside the backoff window the caller gets the stored cause");
        let counted = assert_ok!(daemon.state().await).iter().map(|served| (served["starts"].clone(), served["failures"].clone())).collect_vec();
        assert_eq!(counted, [(json!(1), json!(1))], "a request inside the backoff window starts no process");
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn sessions_of_either_lifecycle_reach_servers_of_either_lifecycle() -> Result<(), Failure> {
    scoped(async |root| {
        let daemon = Daemon::started(root, &[], &[]).await;
        let rows =
            [([].as_slice(), ProtocolVersion::LATEST, Ok("new".to_owned())), (["--speaks", "legacy"].as_slice(), ProtocolVersion::LATEST_WITH_INITIALIZE, Err(Some(ErrorCode::METHOD_NOT_FOUND)))];
        for (arguments, protocol, answered) in rows {
            let modern = ClientLifecycleMode::Auto { preferred_versions: vec![ProtocolVersion::LATEST], legacy_version: None };
            let old = Agent { marker: "old", ..Agent::default() };
            let legacy = assert_ok!(daemon.opened(old.clone(), arguments, &[], ClientLifecycleMode::Initialize).await);
            let current = assert_ok!(daemon.opened(Agent { marker: "new", ..Agent::default() }, arguments, &[], modern).await);
            assert_eq!(legacy.server().await, current.server().await, "{protocol} server: sessions of both lifecycles share one process");
            assert_eq!(assert_ok!(legacy.called("ask", object!({ "question": "who" })).await), "old", "{protocol} server: the initialize session answers its own question");
            let asked = current.called("ask", object!({ "question": "who" })).await.map_err(|error| match error {
                ServiceError::McpError(refused) => Some(refused.code),
                _ => None,
            });
            assert_eq!(asked, answered, "{protocol} server: the discover session answers an input-required result, and a server request finds no session to ask");
            assert_ok!(legacy.called("slow", object!({ "millis": 100, "steps": 2 })).await);
            reported(&old, 2.0).await;
            let spoken = assert_ok!(daemon.state().await).iter().filter(|served| served["arguments"] == json!(arguments)).map(|served| served["protocol"].clone()).collect_vec();
            assert_eq!(spoken, [json!(protocol)], "the state report names the protocol the server speaks");
        }
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn server_requests_progress_and_cancellation_reach_the_calling_session() -> Result<(), Failure> {
    scoped(async |root| {
        let daemon = Daemon::started(root, &[], &[]).await;
        let (left, right) = (Agent { marker: "left", ..Agent::default() }, Agent { marker: "right", ..Agent::default() });
        let (one, two) = (daemon.session(left.clone(), &[]).await, daemon.session(right.clone(), &[]).await);
        for (session, marker) in [(&one, "left"), (&two, "right")] {
            assert_eq!(assert_ok!(session.called("ask", object!({ "question": "who" })).await), marker, "a question reaches the session whose call is open");
        }
        assert_ok!(one.called("slow", object!({ "millis": 200, "steps": 4 })).await);
        reported(&left, 4.0).await;
        assert!(*right.progress.borrow() < 1.0, "progress reaches the calling session alone");
        let slow = ClientRequest::CallToolRequest(CallToolRequest::new(CallToolRequestParams::new("slow").with_arguments(object!({ "millis": 60_000, "steps": 1 }))));
        let open = assert_ok!(two.0.peer().send_cancellable_request(slow, PeerRequestOptions::no_options()).await);
        daemon.calls(1).await;
        assert_ok!(open.cancel(None).await);
        daemon.calls(0).await;
        assert_eq!(assert_ok!(two.called("echo", object!({ "text": "after" })).await), "after", "the cancelling session stays usable");
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn idle_server_that_ignores_end_of_input_ends_on_the_terminate_signal() -> Result<(), Failure> {
    scoped(async |root| {
        let mut daemon = Daemon::started(root, &["--idle", "1s"], &[]).await;
        let server = assert_ok!(daemon.opened(Agent::default(), &["--linger", "1m"], &[], ClientLifecycleMode::Initialize).await).server().await;
        let gone = async || Some(Pid::from_u32(server)).filter(|pid| system(server).process(*pid).is_some()).map_or(Ok(()), Err);
        assert_ok!(gone.retry(POLLED).await, "a server past its idle period that stays a minute past end of input ends on the signal that follows");
        assert_eq!(assert_ok!(daemon.process.try_wait()), None, "the daemon stays");
    })
    .await
}
