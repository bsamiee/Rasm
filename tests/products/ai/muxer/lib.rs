use core::future::ready;
use core::net::{Ipv4Addr, SocketAddr};
use core::time::Duration;
use std::collections::HashMap;
use std::io;
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{ExitStatus, Stdio};
use std::sync::Arc;

use backon::{ConstantBuilder, Retryable as _};
use camino::{Utf8Path, Utf8PathBuf};
use http::header::InvalidHeaderValue;
use http::{HeaderName, HeaderValue};
use rmcp::model::{
    CallToolRequestParams, CallToolResult, ClientCapabilities, ClientConfig, ElicitRequestParams, ElicitResult, ElicitationAction, ErrorCode, ErrorData, Implementation, JsonObject,
    ProgressNotificationParam, ProtocolVersion,
};
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, ClientServiceExt as _, NotificationContext, RequestContext, RunningService, ServiceError};
use rmcp::transport::StreamableHttpClientTransport;
use rmcp::transport::streamable_http_client::StreamableHttpClientTransportConfig;
use rmcp::{ClientHandler, RoleClient};
use schemars::JsonSchema;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_path_to_error::Track;
use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, Signal, System, UpdateKind};
use tokio::process::{Child, Command};
use tokio::sync::watch;
use tokio::time::error::Elapsed;
use tokio::{task, time};
use url::Url;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const FIXTURE: &str = "mcp-fixture";
const POLL: Duration = Duration::from_millis(50);
const POLLS: usize = 200;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct Echo {
    pub text: String,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, JsonSchema)]
pub struct Slow {
    pub millis: u64,
    pub steps: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct Ask {
    pub question: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Answer {
    pub answer: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Whoami {
    pub pid: u32,
    pub directory: Option<PathBuf>,
    pub value: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Served {
    pub arguments: Vec<String>,
    pub protocol: Option<ProtocolVersion>,
    pub starts: u32,
    pub failures: usize,
    pub calls: usize,
}

#[derive(Debug, Deserialize)]
struct Snapshot {
    servers: Vec<Served>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "_tag")]
pub enum Cause {
    Handshake { reason: String },
    Unresponsive,
    Exited { status: String, stderr: Vec<String> },
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "_tag")]
pub enum Refused {
    Down { cause: Vec<Cause>, sent: bool, next: String },
    Unrouted { method: String, reason: String },
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("daemon refused with code {}", code.0)]
pub struct Refusal {
    pub code: ErrorCode,
    pub refused: Refused,
}

#[derive(Debug, thiserror::Error)]
pub enum HarnessError {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Processes(#[from] sysinfo::Error),
    #[error(transparent)]
    Http(#[from] reqwest::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Decoded(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Elapsed(#[from] Elapsed),
    #[error(transparent)]
    Closed(#[from] watch::error::RecvError),
    #[error("{} is no UTF-8 path", path.display())]
    Unnamed { path: PathBuf },
    #[error("user {uid} has no account")]
    Account { uid: u32 },
    #[error("{address} names no origin")]
    Origin { address: SocketAddr, source: url::ParseError },
    #[error("{origin} takes no path")]
    Base { origin: Url },
    #[error("{directory} is no header value")]
    Directory { directory: Utf8PathBuf, source: InvalidHeaderValue },
    #[error("daemon at {origin} ended {status} before it answered")]
    Exited { origin: Url, status: ExitStatus },
    #[error("session to {uri} did not open")]
    Connected { uri: Arc<str>, source: Box<ClientInitializeError> },
    #[error("session to {uri} opened where a refusal was expected")]
    Opened { uri: Arc<str> },
    #[error("{tool} call went unanswered")]
    Called { tool: String, source: Box<ServiceError> },
    #[error("refusal carries no data: {message}")]
    Untyped { message: String },
    #[error("process {pid} is gone")]
    Gone { pid: u32 },
    #[error("daemon was reaped before it was signalled")]
    Reaped,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone, Default)]
pub struct Agent {
    pub marker: String,
    pub progress: watch::Sender<usize>,
}

impl ClientHandler for Agent {
    fn get_info(&self) -> ClientConfig { ClientConfig::new(ClientCapabilities::builder().enable_elicitation().build(), Implementation::new("agent", "0.0.0")) }

    fn create_elicitation(&self, _: ElicitRequestParams, _: RequestContext<RoleClient>) -> impl Future<Output = Result<ElicitResult, ErrorData>> + Send + '_ {
        let content = serde_json::to_value(Answer { answer: self.marker.clone() }).map_err(|error| ErrorData::internal_error(error.to_string(), None));
        ready(content.map(|content| ElicitResult::new(ElicitationAction::Accept).with_content(content)))
    }

    fn on_progress(&self, _: ProgressNotificationParam, _: NotificationContext<RoleClient>) -> impl Future<Output = ()> + Send + '_ {
        self.progress.send_modify(|seen| *seen += 1);
        ready(())
    }
}

#[derive(Debug)]
pub struct Daemon {
    process: Child,
    origin: Url,
    client: reqwest::Client,
    home: Utf8PathBuf,
    fixture: Utf8PathBuf,
}

impl Daemon {
    pub fn server(&self, program: &str, arguments: &[&str], variables: &[(&str, &str)]) -> Result<StreamableHttpClientTransportConfig, HarnessError> {
        let mut url = self.origin.clone();
        url.path_segments_mut().map_err(|()| HarnessError::Base { origin: self.origin.clone() })?.clear().push(program).extend(arguments);
        url.query_pairs_mut().append_pair("HOME", self.home.as_str()).extend_pairs(variables);
        Ok(StreamableHttpClientTransportConfig::with_uri(url.as_str()))
    }

    pub fn fixture(&self, arguments: &[&str], variables: &[(&str, &str)]) -> Result<StreamableHttpClientTransportConfig, HarnessError> { self.server(self.fixture.as_str(), arguments, variables) }

    pub fn terminate(&self) -> Result<bool, HarnessError> {
        let pid = Pid::from_u32(self.process.id().ok_or(HarnessError::Reaped)?);
        let mut system = System::new()?;
        system.refresh_processes(ProcessesToUpdate::Some(&[pid]), true);
        Ok(system.process(pid).and_then(|process| process.kill_with(Signal::Term)) == Some(true))
    }

    pub async fn wait(&mut self) -> io::Result<ExitStatus> { self.process.wait().await }

    pub async fn servers(&self) -> Result<Vec<Served>, HarnessError> { state(&self.client, &self.origin).await }

    pub async fn settled(&self, reached: impl Fn(&[Served]) -> bool) -> Result<Vec<Served>, HarnessError> {
        let polled = async || match self.servers().await {
            Ok(held) if reached(&held) => Ok(held),
            Ok(held) => Err(Ok(held)),
            Err(error) => Err(Err(error)),
        };
        polled.retry(ConstantBuilder::new().with_delay(POLL).with_max_times(POLLS)).await.or_else(|last| last)
    }
}

#[derive(Debug)]
pub struct Isolated {
    pub root: Utf8PathBuf,
    pub muxer: Utf8PathBuf,
    pub fixture: Utf8PathBuf,
}

impl Isolated {
    pub fn new(root: &Path, muxer: &str, fixture: &str) -> Result<Self, HarnessError> {
        const MUXER: &str = "mcp-muxer";
        let root = Utf8Path::from_path(root).ok_or_else(|| HarnessError::Unnamed { path: root.to_owned() })?.to_owned();
        let held = |binary: &str, built: &str| {
            let held = root.join(binary);
            fs_err::hard_link(built, &held).map(|()| held)
        };
        let (muxer, fixture) = (held(MUXER, muxer)?, held(FIXTURE, fixture)?);
        Ok(Self { root, muxer, fixture })
    }

    pub async fn daemon(&self, options: &[&str], variables: &[(&str, &str)]) -> Result<Daemon, HarnessError> {
        let address = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?.local_addr()?;
        let origin = Url::parse(&format!("http://{address}/")).map_err(|source| HarnessError::Origin { address, source })?;
        let mut command = Command::new(&self.muxer);
        command
            .arg("--listen")
            .arg(address.to_string())
            .args(["--log-target", "file", "--log-level", "debug", "--output-dir"])
            .arg(self.root.join("logs"))
            .args(options)
            .envs(variables.iter().copied())
            .env("HOME", &self.root)
            .current_dir(&self.root)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let (mut process, client) = (command.spawn()?, reqwest::Client::builder().build()?);
        let answered = (async || state(&client, &origin).await).retry(ConstantBuilder::new().with_delay(POLL).with_max_times(POLLS));
        let ended = tokio::select! {
            status = process.wait() => Some(status?),
            snapshot = answered => snapshot.map(|_: Vec<Served>| None)?,
        };
        match ended {
            Some(status) => Err(HarnessError::Exited { origin, status }),
            None => Ok(Daemon { process, origin, client, home: self.root.clone(), fixture: self.fixture.clone() }),
        }
    }

    pub async fn ended(&self) -> Result<usize, HarnessError> {
        let root = fs_err::tokio::canonicalize(&self.root).await?;
        let waited = task::spawn_blocking(move || {
            let mut system = System::new()?;
            system.refresh_processes_specifics(ProcessesToUpdate::All, true, ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always));
            let started = Vec::from_iter(system.processes().values().filter(|process| process.cwd() == Some(&root)));
            let signalled = started.iter().filter(|process| process.kill_with(Signal::Term) == Some(true));
            Ok::<_, HarnessError>(Vec::from_iter(signalled).into_iter().filter_map(|process| process.wait()).count())
        });
        waited.await.map_err(io::Error::from)?
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn decoded<T>(bytes: &[u8]) -> Result<T, HarnessError>
where T: DeserializeOwned {
    let mut decoder = serde_json::Deserializer::from_slice(bytes);
    let value = serde_path_to_error::deserialize(&mut decoder)?;
    decoder.end().map(|()| value).map_err(|source| serde_path_to_error::Error::new(Track::new().path(), source).into())
}

async fn state(client: &reqwest::Client, origin: &Url) -> Result<Vec<Served>, HarnessError> {
    let answered = client.get(origin.clone()).send().await?.error_for_status()?.bytes().await?;
    decoded::<Snapshot>(&answered).map(|snapshot| snapshot.servers)
}

pub fn placed(server: StreamableHttpClientTransportConfig, directory: &Utf8Path) -> Result<StreamableHttpClientTransportConfig, HarnessError> {
    const DIRECTORY: HeaderName = HeaderName::from_static("mcp-muxer-directory");
    let stated = HeaderValue::try_from(directory.as_str()).map_err(|source| HarnessError::Directory { directory: directory.to_owned(), source })?;
    Ok(server.custom_headers(HashMap::from([(DIRECTORY, stated)])))
}

pub async fn session(agent: Agent, server: StreamableHttpClientTransportConfig, lifecycle: ClientLifecycleMode) -> Result<RunningService<RoleClient, Agent>, HarnessError> {
    let uri = Arc::clone(&server.uri);
    agent.serve_with_lifecycle(StreamableHttpClientTransport::from_config(server), lifecycle).await.map_err(|source| HarnessError::Connected { uri, source: Box::new(source) })
}

pub async fn refusal(agent: Agent, server: StreamableHttpClientTransportConfig, lifecycle: ClientLifecycleMode) -> Result<Refusal, HarnessError> {
    fn answered(refused: ClientInitializeError) -> Result<ErrorData, Box<ClientInitializeError>> {
        match refused {
            ClientInitializeError::JsonRpcError(answer) => Ok(answer),
            ClientInitializeError::LegacyFallbackFailed { discover: _, fallback } => answered(*fallback),
            other => Err(Box::new(other)),
        }
    }
    let uri = Arc::clone(&server.uri);
    match agent.serve_with_lifecycle(StreamableHttpClientTransport::from_config(server), lifecycle).await {
        Ok(_opened) => Err(HarnessError::Opened { uri }),
        Err(refused) => typed(answered(refused).map_err(|source| HarnessError::Connected { uri, source })?),
    }
}

#[must_use]
pub fn modern() -> ClientLifecycleMode { ClientLifecycleMode::Auto { preferred_versions: vec![ProtocolVersion::LATEST], legacy_version: None } }

pub fn call(tool: &'static str, arguments: &impl Serialize) -> Result<CallToolRequestParams, HarnessError> {
    let arguments = serde_path_to_error::deserialize::<_, JsonObject>(serde_json::to_value(arguments)?)?;
    Ok(CallToolRequestParams::new(tool).with_arguments(arguments))
}

pub async fn called(running: &RunningService<RoleClient, Agent>, params: CallToolRequestParams) -> Result<CallToolResult, HarnessError> {
    let tool = params.name.to_string();
    running.call_tool(params).await.map_err(|source| HarnessError::Called { tool, source: Box::new(source) })
}

pub async fn outcome(running: &RunningService<RoleClient, Agent>, params: CallToolRequestParams) -> Result<Result<String, Refusal>, HarnessError> {
    let tool = params.name.to_string();
    match running.call_tool(params).await {
        Ok(answered) => Ok(Ok(text(&answered))),
        Err(ServiceError::McpError(answer)) => typed(answer).map(Err),
        Err(other) => Err(HarnessError::Called { tool, source: Box::new(other) }),
    }
}

fn typed(answer: ErrorData) -> Result<Refusal, HarnessError> {
    let ErrorData { code, message, data } = answer;
    let data = data.ok_or_else(|| HarnessError::Untyped { message: message.into_owned() })?;
    Ok(Refusal { code, refused: serde_path_to_error::deserialize(data)? })
}

pub async fn reached(count: &watch::Sender<usize>, expected: usize) -> Result<usize, HarnessError> {
    let mut seen = count.subscribe();
    Ok(time::timeout(Duration::from_secs(5), seen.wait_for(|held| *held >= expected)).await?.map(|held| *held)?)
}

#[must_use]
pub fn text(result: &CallToolResult) -> String { result.content.iter().filter_map(|block| block.as_text().map(|text| text.text.as_str())).collect() }

pub async fn exited(process: u32) -> Result<Option<ExitStatus>, HarnessError> {
    let waited = task::spawn_blocking(move || {
        let (mut system, pid) = (System::new()?, Pid::from_u32(process));
        system.refresh_processes(ProcessesToUpdate::Some(&[pid]), true);
        Ok::<_, HarnessError>(system.process(pid).and_then(sysinfo::Process::wait))
    });
    waited.await.map_err(io::Error::from)?
}
