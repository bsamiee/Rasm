#![feature(default_field_values, error_reporter, lock_value_accessors, nonpoison_mutex, sync_nonpoison)]
#![cfg_attr(windows, feature(windows_by_handle))]

use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
use std::io;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use axum::Router;
use axum::extract::{Request, State};
use axum::response::{IntoResponse as _, Json, Response};
use axum::routing::get;
use backon::ExponentialBuilder;
use clap::Parser;
use http::StatusCode;
use http::uri::Authority;
use jiff::Timestamp;
use jiff::fmt::friendly::SpanParser;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use opentelemetry::global;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_cli::{CommandError, Invocation};
use rasm_http::HttpError;
use rasm_mcp::{Connection, Forward, IdleTimeout, Liveness, Policy, Proxy, Status};
use rasm_telemetry::metrics;
use rasm_telemetry::process::Program;
use rmcp::model::Implementation;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use serde::Serialize;
use tokio::runtime::Builder;
use tokio::sync::watch;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;
use tower::ServiceExt as _;
use tracing::Instrument as _;
use tracing_subscriber::layer::Identity;

use self::command::{Binary, Command, Spawned};

// --- [TYPES] ---------------------------------------------------------------------------

type Served = StreamableHttpService<Connection<Forward>, LocalSessionManager>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PORT: u16 = 7492;
const BACKLOG: u32 = 1024;
const GRACE: Duration = Duration::from_secs(10);
const CHECK: Duration = Duration::from_secs(5);
const IDLE: IdleTimeout = IdleTimeout { ratio: 300, floor: Duration::from_mins(1), ceiling: Duration::from_hours(2) };

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(version, about = "Serves each stdio MCP server over Streamable HTTP from one process every agent session shares", long_about = None)]
#[command(after_help = "A request path names the program and its arguments, one percent-encoded segment each, and its query names each variable the server receives.\n\
Requests naming the same program, arguments, variables, and directory share one server process, which runs in the directory the mcp-muxer-directory header names, else the home folder.\n\
A server starts on the first request it gets, in the variables a login of the user's account yields under the declared ones.\n\
A server stops once it has been idle for 300 times its start cost between 1m and 2h.\n\
The daemon replaces a server once its program resolves to another file and no call is in flight, and exits for the service manager to restart it once its own executable changes.\n\
GET / prints the daemon state as JSON.")]
struct Cli {
    #[arg(long, value_name = "HOST[:PORT]", default_value_t = Authority::from_static("127.0.0.1"), help = "Address the daemon listens on, port 7492 unless stated")]
    listen: Authority,
    #[arg(long, value_name = "DURATION", value_parser = |text: &str| SpanParser::new().parse_unsigned_duration(text))]
    #[arg(help = "Time a server stays up after its last call, default 300 times its start cost between 1m and 2h")]
    idle: Option<Duration>,
}

#[derive(derive_more::Debug, Clone)]
struct Instance {
    proxy: Proxy,
    #[debug(skip)]
    served: Served,
}

#[derive(Debug, Serialize)]
struct Snapshot {
    pid: u32,
    started: Timestamp,
    memory: Option<u64>,
    servers: Vec<Server>,
}

#[derive(Debug, Serialize)]
struct Server {
    #[serde(flatten)]
    command: Command,
    #[serde(flatten)]
    status: Status,
    #[serde(flatten)]
    spawned: Spawned,
    memory: Option<u64>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum MuxerError {
    #[error(transparent)]
    Entry(#[from] CommandError),
    #[error(transparent)]
    Http(HttpError<io::Error>),
    #[error("cannot read this executable")]
    Executable { source: io::Error },
}

impl From<MuxerError> for sysexits::ExitCode {
    fn from(value: MuxerError) -> Self {
        match value {
            MuxerError::Entry(error) => error.into(),
            MuxerError::Http(error) => error.into(),
            MuxerError::Executable { source } => source.into(),
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(derive_more::Debug)]
struct Daemon {
    bound: core::net::SocketAddr,
    home: PathBuf,
    idle: Option<Duration>,
    executable: (PathBuf, Binary),
    started: Timestamp,
    instances: tokio::sync::Mutex<BTreeMap<Command, Instance>>,
    servers: watch::Sender<BTreeMap<Command, Spawned>>,
    #[debug(skip)]
    memory: Option<Box<dyn Fn() -> BTreeMap<u32, u64> + Send + Sync>>,
    checked: Mutex<Instant>,
    superseded: CancellationToken,
    tasks: TaskTracker,
}

impl Daemon {
    async fn instance(&self, command: Command) -> Instance {
        let mut instances = self.instances.lock().await;
        if let Some(held) = instances.get(&command) {
            return held.clone();
        }
        let policy = Policy {
            client: Implementation::new(env!("CARGO_PKG_NAME"), env!("CARGO_PKG_VERSION")),
            root: command.directory.clone(),
            restart: ExponentialBuilder::new().with_min_delay(Duration::from_secs(1)).with_max_delay(Duration::from_mins(5)).without_max_times(),
            handshake: Duration::from_secs(30),
            liveness: Some(Liveness { quiet: Duration::from_mins(2), grace: Duration::from_mins(1) }),
            idle: self.idle.map_or(IDLE, |idle| IdleTimeout { ratio: 0, floor: idle, ceiling: idle }),
        };
        let proxy = Proxy::new(policy).await;
        let span = tracing::info_span!(parent: None, "server", program = %command.program.display(), directory = %command.directory.display());
        drop(self.tasks.spawn(proxy.clone().run(command::connect(command.clone(), self.servers.clone())).instrument(span)));
        let served = proxy.http(self.bound, StreamableHttpServerConfig::default());
        let instance = Instance { proxy, served };
        instances.insert(command, instance.clone());
        instance
    }

    async fn check(&self, command: &Command, proxy: &Proxy) {
        let due = self.checked.with_mut(|checked| (checked.elapsed() >= CHECK).then(|| *checked = Instant::now()).is_some());
        if !due {
            return;
        }
        if command::moved(command, &self.servers).await {
            tracing::info!(program = %command.program.display(), "server program resolves to another file, server replaced");
            proxy.replace();
        }
        let (path, held) = &self.executable;
        if Binary::read(path).is_ok_and(|current| current != *held) {
            tracing::info!("executable replaced, exiting for the service manager to start the new build");
            self.superseded.cancel();
        }
    }

    async fn snapshot(&self) -> Snapshot {
        let (own, spawned) = (std::process::id(), self.servers.borrow().clone());
        let readings = self.memory.as_ref().map_or_default(|read| read());
        let memory = |pid: Option<u32>| pid.and_then(|pid| readings.get(&pid).copied());
        let instances = Vec::from_iter(self.instances.lock().await.iter().map(|(command, instance)| (command.clone(), instance.proxy.status())));
        let servers = instances.into_iter().map(|(command, status)| {
            let spawned = spawned.get(&command).cloned().unwrap_or_default();
            let used = memory(spawned.pid);
            Server { command, status, spawned, memory: used }
        });
        Snapshot { pid: own, started: self.started, memory: memory(Some(own)), servers: servers.collect() }
    }
}

impl rasm_http::Service for Daemon {
    type Error = io::Error;

    fn router(self: Arc<Self>, _: CancellationToken) -> Router { Router::new().route("/", get(snapshot)).fallback(routed).with_state(self) }

    async fn lifetime(&self, stopping: CancellationToken) -> io::Result<()> {
        tokio::select! {
            () = stopping.cancelled() => {}
            () = self.superseded.cancelled() => {}
        }
        Ok(())
    }

    async fn drain(&self) -> io::Result<()> {
        let instances = Vec::from_iter(self.instances.lock().await.values().map(|instance| instance.proxy.clone()));
        futures::future::join_all(instances.iter().map(Proxy::stop)).await;
        self.tasks.close();
        self.tasks.wait().await;
        Ok(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn snapshot(State(daemon): State<Arc<Daemon>>) -> Json<Snapshot> { Json(daemon.snapshot().await) }

async fn routed(State(daemon): State<Arc<Daemon>>, request: Request) -> Response {
    let (parts, body) = request.into_parts();
    match Command::requested(&parts, &daemon.home) {
        Ok(command) => {
            let Instance { proxy, served } = daemon.instance(command.clone()).await;
            daemon.check(&command, &proxy).await;
            served.oneshot(Request::from_parts(parts, body)).await.into_response()
        }
        Err(refused) => (StatusCode::BAD_REQUEST, Report::new(&refused).to_string()).into_response(),
    }
}

async fn run(invocation: Invocation<Cli>) -> Result<ExitCode, NEVec<MuxerError>> {
    let Invocation { args: Cli { listen, idle }, executable, styles: _, folders: _, filter: _, parent: _, settings: _, export: _ } = invocation;
    let held = Binary::read(&executable).map_err(|source| NEVec::new(MuxerError::Executable { source }))?;
    let home = dirs::home_dir().ok_or_else(|| NEVec::new(MuxerError::Executable { source: io::ErrorKind::NotFound.into() }))?;
    let signals = rasm_cli::signals().map_err(|error| NEVec::new(error.into()))?;
    let failed = |errors: NEVec<HttpError<io::Error>>| errors.into_nonempty_iter().map(MuxerError::Http).collect::<NEVec<_>>();
    let bound = rasm_http::bind::<io::Error>([listen], PORT, BACKLOG).await.map_err(failed)?;
    let listeners = Vec::from_iter(bound.into_iter().flat_map(|(_, listeners)| listeners));
    let address = listeners.first().map(|(address, _)| *address).ok_or_else(|| NEVec::new(MuxerError::Executable { source: io::ErrorKind::AddrNotAvailable.into() }))?;
    let servers = watch::Sender::<BTreeMap<Command, Spawned>>::default();
    let (watched, own) = (servers.subscribe(), std::process::id());
    let memory = metrics::process(&*global::meter_provider(), move || Vec::from_iter(watched.borrow().values().filter_map(|server| server.pid).chain([own])));
    let daemon = Arc::new(Daemon {
        bound: address,
        home,
        idle,
        executable: (executable, held),
        started: Timestamp::now(),
        instances: tokio::sync::Mutex::default(),
        servers,
        memory: memory.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "process metrics unavailable")).ok().map(|read| Box::new(read) as Box<_>),
        checked: Mutex::new(Instant::now()),
        superseded: CancellationToken::new(),
        tasks: TaskTracker::new(),
    });
    let accepted = async |router, stopping| rasm_http::accept(listeners.into_iter().map(|(_, listener)| listener), router, stopping).await;
    rasm_http::serve(daemon, accepted, signals, GRACE).await.map_err(failed)?;
    Ok(ExitCode::SUCCESS)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod command;

fn main() -> ExitCode {
    rasm_cli::run(
        Program { scopes: Vec::from_iter([env!("CARGO_CRATE_NAME"), "rasm_http", "rasm_mcp", "rasm_process"].map(|scope| (scope, None))), .. },
        io::stderr,
        Identity::new(),
        |_: &Cli| Builder::new_multi_thread(),
        run,
    )
}
