#![feature(default_field_values, error_reporter, lock_value_accessors, nonpoison_mutex, sync_nonpoison, try_blocks_heterogeneous)]
#![cfg_attr(windows, feature(windows_by_handle))]

use core::net::SocketAddr;
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
use std::process::{self, ExitCode};
use std::sync::Arc;
use std::sync::nonpoison::Mutex;
use std::{io, panic};

use axum::Router;
use axum::body::Body;
use axum::extract::{Request, State};
use axum::response::{IntoResponse as _, Json};
use axum::routing::get;
use backon::ExponentialBuilder;
use clap::Parser;
use futures::future::join_all;
use futures::{FutureExt as _, StreamExt as _, stream};
use http::Method;
use http::uri::Authority;
use jiff::Timestamp;
use jiff::fmt::friendly::{SpanParser, SpanPrinter};
use moka::future::Cache;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use opentelemetry::global;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_cli::{CommandError, CommandOperation, Invocation};
use rasm_http::HttpError;
use rasm_mcp::{Connection, Forward, IdleTimeout, Liveness, Policy, Proxy, Status};
use rasm_telemetry::metrics;
use rasm_telemetry::process::Program;
use rmcp::model::Implementation;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use serde::Serialize;
use tokio::runtime::Builder;
use tokio::task;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;
use tracing::Instrument as _;
use tracing_subscriber::layer::Identity;

use self::command::{Binary, Command, DIRECTORY, Launch};

// --- [CONSTANTS] -----------------------------------------------------------------------

const PORT: u16 = 7492;
const IDLE: IdleTimeout = IdleTimeout { ratio: 300, floor: Duration::from_mins(1), ceiling: Duration::from_hours(2) };

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(version, about, long_about = None)]
#[command(after_help = format!("A request path names the program and its arguments, one percent-encoded segment each, and its query names each variable the server receives.\n\
Requests naming the same program, arguments, variables, and directory share one server process, which runs in the directory the {DIRECTORY} header names, else the home folder.\n\
A server starts on the first request it gets, in the variables a login of the user's account yields under the declared ones.\n\
The daemon replaces a server once its program resolves to another file and no call is in flight, and exits for the service manager to restart it once its own executable changes.\n\
GET / prints the daemon state as JSON."))]
struct Cli {
    #[arg(long, value_name = "HOST[:PORT]", default_value_t = Authority::from_static("127.0.0.1"), help = format!("Address the daemon listens on, port {PORT} unless stated"))]
    listen: Authority,
    #[arg(long, value_name = "DURATION", value_parser = |text: &str| SpanParser::new().parse_unsigned_duration(text))]
    #[arg(help = format!(
        "Time a server stays up after its last call, default {} times its start cost between {} and {}",
        IDLE.ratio,
        SpanPrinter::new().unsigned_duration_to_string(&IDLE.floor),
        SpanPrinter::new().unsigned_duration_to_string(&IDLE.ceiling),
    ))]
    idle: Option<Duration>,
}

#[derive(derive_more::Debug)]
struct Instance {
    proxy: Proxy,
    #[debug(skip)]
    http: StreamableHttpService<Connection<Forward>, LocalSessionManager>,
    launch: Arc<Mutex<Launch>>,
}

#[derive(Debug, Serialize)]
struct Snapshot<'listed> {
    pid: u32,
    started: Timestamp,
    memory: Option<u64>,
    servers: Vec<Server<'listed>>,
}

#[derive(Debug, Serialize)]
struct Server<'listed> {
    #[serde(flatten)]
    command: &'listed Command,
    #[serde(flatten)]
    status: Status,
    #[serde(flatten)]
    launch: Launch,
    memory: Option<u64>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum MuxerError {
    #[error(transparent)]
    Entry(#[from] CommandError),
    #[error(transparent)]
    Http(HttpError<io::Error>),
    #[error("platform names no home folder")]
    Home,
}

impl From<MuxerError> for sysexits::ExitCode {
    fn from(value: MuxerError) -> Self {
        match value {
            MuxerError::Entry(error) => error.into(),
            MuxerError::Http(error) => error.into(),
            MuxerError::Home => Self::Config,
        }
    }
}

impl From<MuxerError> for NEVec<MuxerError> {
    fn from(value: MuxerError) -> Self { Self::new(value) }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(derive_more::Debug)]
struct Daemon {
    bound: SocketAddr,
    policy: Policy,
    build: Binary,
    started: Timestamp,
    instances: Cache<Command, Arc<Instance>>,
    #[debug(skip)]
    memory: Option<Box<dyn Fn() -> BTreeMap<u32, u64> + Send + Sync>>,
    checked: Mutex<Instant>,
    superseded: CancellationToken,
    tasks: TaskTracker,
}

impl Daemon {
    async fn instance(&self, command: &Command) -> (Arc<Instance>, bool) {
        let created = async {
            let proxy = Proxy::new(Policy { root: command.directory.clone(), ..self.policy.clone() }).await;
            let launch = Arc::<Mutex<Launch>>::default();
            let span = tracing::info_span!(parent: None, "server", program = %command.program.display(), directory = %command.directory.display());
            let server = command.clone();
            let record = Arc::clone(&launch);
            drop(self.tasks.spawn(proxy.clone().run(move |stop| command::start(server.clone(), Arc::clone(&record), stop)).instrument(span)));
            let http = proxy.http(self.bound, StreamableHttpServerConfig::default());
            Arc::new(Instance { proxy, http, launch })
        };
        let entry = self.instances.entry_by_ref(command).or_insert_with(created).await;
        let fresh = entry.is_fresh();
        let instance = entry.into_value();
        if self.tasks.is_closed() {
            let proxy = instance.proxy.clone();
            drop(self.tasks.spawn(async move { proxy.stop().await }));
        }
        (instance, fresh)
    }

    fn check(self: &Arc<Self>) {
        const CHECK: Duration = Duration::from_secs(5);
        let due = self.checked.with_mut(|checked| {
            let due = checked.elapsed() >= CHECK;
            if due {
                *checked = Instant::now();
            }
            due
        });
        if due {
            drop(self.tasks.spawn(Arc::clone(self).sweep()));
        }
    }

    async fn sweep(self: Arc<Self>) {
        let servers = stream::iter(self.instances.iter()).for_each_concurrent(None, async |(command, instance)| {
            let Launch { binary: Some(held), pid: _, search } = instance.launch.get_cloned() else { return };
            match command::locate(command.program.clone(), search, command.directory.clone()).await {
                Ok(found) if found != held => {
                    tracing::info!(program = %command.program.display(), "server program resolves to another file, server replaced");
                    instance.proxy.replace();
                }
                Ok(_) => {}
                Err(error) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), program = %command.program.display(), "server program unread"),
            }
        });
        let path = self.build.path.clone();
        let executable = task::spawn_blocking(move || Binary::read(path)).map(|read| read.unwrap_or_else(|error| panic::resume_unwind(error.into_panic())));
        let ((), current) = tokio::join!(servers, executable);
        match current {
            Ok(current) if current != self.build => {
                tracing::info!("executable replaced, exiting for the service manager to start the new build");
                self.superseded.cancel();
            }
            Ok(_) => {}
            Err(error) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "executable unread"),
        }
    }
}

impl rasm_http::Service for Daemon {
    type Error = io::Error;

    fn router(self: Arc<Self>, stopping: CancellationToken) -> Router {
        let snapshot = async |State(Routes { daemon, stopping: _ }): State<Routes>| {
            let mut instances = Vec::from_iter(daemon.instances.iter());
            instances.sort_by(|(left, _), (right, _)| left.cmp(right));
            let readings = daemon.memory.as_ref().map_or_default(|read| read());
            let memory = |pid: Option<u32>| pid.and_then(|pid| readings.get(&pid).copied());
            let servers = instances.iter().map(|(command, instance)| {
                let launch = instance.launch.get_cloned();
                let resident = memory(launch.pid);
                Server { command, status: instance.proxy.status(), launch, memory: resident }
            });
            let own = process::id();
            Json(Snapshot { pid: own, started: daemon.started, memory: memory(Some(own)), servers: servers.collect() }).into_response()
        };
        let forward = async |State(Routes { daemon, stopping: closing }): State<Routes>, command: Command, request: Request| {
            let (instance, fresh) = daemon.instance(&command).await;
            daemon.check();
            let method = request.method().clone();
            let response = instance.http.handle(request).await.map(Body::new);
            if fresh && response.status().is_client_error() && instance.proxy.status().starts == 0 {
                daemon.instances.invalidate(&command).await;
                instance.proxy.stop().await;
            }
            match method {
                Method::GET => response.map(|stream| Body::from_stream(stream.into_data_stream().take_until(closing.cancelled_owned()))),
                _ => response,
            }
        };
        Router::new().route("/", get(snapshot)).fallback(forward).with_state(Routes { daemon: self, stopping })
    }

    async fn lifetime(&self, stopping: CancellationToken) -> io::Result<()> {
        tokio::select! {
            () = stopping.cancelled() => {}
            () = self.superseded.cancelled() => {}
        }
        Ok(())
    }

    async fn drain(&self) -> io::Result<()> {
        self.tasks.close();
        let instances = Vec::from_iter(self.instances.iter());
        join_all(instances.iter().map(|(_, instance)| instance.proxy.stop())).await;
        self.tasks.wait().await;
        Ok(())
    }
}

#[derive(Debug, Clone)]
struct Routes {
    daemon: Arc<Daemon>,
    stopping: CancellationToken,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn run(invocation: Invocation<Cli>) -> Result<(), NEVec<MuxerError>> {
    const BACKLOG: u32 = 1024;
    const GRACE: Duration = Duration::from_secs(10);
    let Invocation { args: Cli { listen, idle }, executable, styles: _, folders: _, filter: _, parent: _, settings: _, export: _ } = invocation;
    let build = Binary::read(executable).map_err(|source| MuxerError::Entry(CommandError::Io { operation: CommandOperation::Executable, source }))?;
    let home = dirs::home_dir().ok_or(MuxerError::Home)?;
    let signals = rasm_cli::signals().map_err(MuxerError::Entry)?;
    let wrap = |errors: NEVec<HttpError<io::Error>>| errors.into_nonempty_iter().map(MuxerError::Http).collect::<NEVec<_>>();
    let bound = rasm_http::bind::<io::Error>([listen.clone()], PORT, BACKLOG).await.map_err(wrap)?;
    let (_, listeners) = bound.into_iter().next().ok_or(MuxerError::Http(HttpError::Resolve { authority: listen, source: None }))?;
    let instances = Cache::<Command, Arc<Instance>>::builder().build();
    let pids = {
        let instances = instances.clone();
        move || Vec::from_iter(instances.iter().filter_map(|(_, instance)| instance.launch.lock().pid).chain([process::id()]))
    };
    let memory = match metrics::process(&*global::meter_provider(), pids) {
        Ok(read) => Some(Box::new(read) as Box<dyn Fn() -> BTreeMap<u32, u64> + Send + Sync>),
        Err(error) => {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process metrics unavailable");
            None
        }
    };
    let daemon = Arc::new(Daemon {
        bound: listeners.first().0,
        policy: Policy {
            client: Implementation::new(env!("CARGO_PKG_NAME"), env!("CARGO_PKG_VERSION")),
            root: home,
            restart: ExponentialBuilder::new().with_min_delay(Duration::from_secs(1)).with_max_delay(Duration::from_mins(5)).without_max_times(),
            handshake: Duration::from_secs(30),
            liveness: Some(Liveness { quiet: Duration::from_mins(2), grace: Duration::from_mins(1) }),
            idle: idle.map_or(IDLE, |idle| IdleTimeout { ratio: 0, floor: idle, ceiling: idle }),
        },
        build,
        started: Timestamp::now(),
        instances,
        memory,
        checked: Mutex::new(Instant::now()),
        superseded: CancellationToken::new(),
        tasks: TaskTracker::new(),
    });
    let accepted = async |router, stopping| rasm_http::accept(listeners.into_iter().map(|(_, listener)| listener), router, stopping).await;
    rasm_http::serve(daemon, accepted, signals, GRACE).await.map_err(wrap)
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
