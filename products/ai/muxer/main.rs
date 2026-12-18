#![feature(default_field_values, deref_patterns, error_reporter, lock_value_accessors, nonpoison_mutex, sync_nonpoison, try_blocks_heterogeneous)]

use core::future::ready;
use core::net::SocketAddr;
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
use std::io;
use std::path::PathBuf;
use std::process::{self, ExitCode};
use std::sync::Arc;

use axum::Router;
use axum::body::Body;
use axum::extract::{Request, State};
use axum::response::{IntoResponse as _, Json};
use axum::routing::get;
use clap::{Args, Parser};
use futures::future::OptionFuture;
use futures::{FutureExt as _, Stream, StreamExt as _, stream};
use http::uri::Authority;
use jiff::Timestamp;
use jiff::fmt::friendly::{SpanParser, SpanPrinter};
use moka::Entry;
use moka::future::Cache;
use nonempty_collections::NEVec;
use opentelemetry::global;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_cli::{CommandError, CommandOperation, Invocation};
use rasm_http::HttpError;
use rasm_telemetry::metrics;
use rasm_telemetry::process::Program;
use rmcp::transport::StreamableHttpService;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use serde::Serialize;
use tokio::runtime::Builder;
use tokio::sync::Notify;
use tokio::time;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;
use tracing::Instrument as _;
use tracing_subscriber::layer::Identity;

use self::command::{Binary, Command, DIRECTORY, Placement, Route};
use self::proxy::session::Session;
use self::proxy::{Proxy, Status};

// --- [CONSTANTS] -----------------------------------------------------------------------

const PORT: u16 = 7492;
const IDLE_RATIO: u32 = 300;
const IDLE_FLOOR: Duration = Duration::from_mins(1);
const IDLE_CEILING: Duration = Duration::from_hours(2);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(version, about, long_about = None)]
#[command(after_help = format!("A request path names the program and its arguments, one percent-encoded segment each, and its query names each variable the server receives.\n\
Requests naming the same program, arguments, variables, and directory share one server process, which runs in the absolute directory the {DIRECTORY} header names, else the home folder.\n\
A {DIRECTORY} header of {roots} defers the directory to the session: the first request after initialize asks the client for its roots, and the session joins the server of the first root naming a directory.\n\
A directory at the filesystem root starts no server, so a header or root naming it is refused.\n\
A server starts on the first request it gets, in the variables a login of the user's account yields under the declared ones.\n\
The daemon replaces a server once its program resolves to another file and no call is in flight, and exits for the service manager to restart it once its own executable changes.\n\
GET / prints the daemon state as JSON.", roots = <&'static str>::from(Placement::Roots)))]
struct Cli {
    #[arg(long, value_name = "HOST[:PORT]", default_value_t = Authority::from_static("127.0.0.1"), help = format!("Address the daemon listens on, port {PORT} unless stated"))]
    listen: Authority,
    #[command(flatten)]
    timeouts: Timeouts,
}

#[derive(Debug, Clone, Copy, Args)]
struct Timeouts {
    #[arg(long, value_name = "DURATION", value_parser = Self::duration, default_value = "5m", help = "Time allowed for a server to complete MCP initialization")]
    startup_timeout: Duration,
    #[arg(long, value_name = "DURATION", value_parser = Self::duration)]
    #[arg(help = format!(
        "Time a server stays up after its last call, default {IDLE_RATIO} times its start cost between {} and {}",
        SpanPrinter::new().unsigned_duration_to_string(&IDLE_FLOOR),
        SpanPrinter::new().unsigned_duration_to_string(&IDLE_CEILING),
    ))]
    idle: Option<Duration>,
}

impl Timeouts {
    fn duration(text: &str) -> Result<Duration, jiff::Error> { SpanParser::new().parse_unsigned_duration(text) }

    fn linger(self, cost: Duration) -> Duration { self.idle.unwrap_or_else(|| cost.saturating_mul(IDLE_RATIO).clamp(IDLE_FLOOR, IDLE_CEILING)) }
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
    memory: Option<u64>,
    #[serde(flatten)]
    status: Status,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum MuxerError {
    #[error(transparent)]
    Entry(#[from] CommandError),
    #[error(transparent)]
    Http(#[from] HttpError),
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

// --- [SERVICES] ------------------------------------------------------------------------

struct Daemon {
    bound: SocketAddr,
    home: PathBuf,
    timeouts: Timeouts,
    build: Binary,
    started: Timestamp,
    proxies: Cache<Command, Arc<Proxy>>,
    sessions: StreamableHttpService<Session, LocalSessionManager>,
    memory: Option<Box<dyn Fn() -> BTreeMap<u32, u64> + Send + Sync>>,
    requested: Notify,
    stopping: CancellationToken,
    tasks: TaskTracker,
}

impl Daemon {
    async fn proxy(&self, command: &Command) -> Entry<Command, Arc<Proxy>> {
        let created = async {
            let span = tracing::info_span!(parent: None, "server", program = %command.endpoint.program.display(), directory = %command.directory.display());
            let proxy = Proxy::new(command.clone(), self.timeouts, self.bound, self.stopping.child_token()).await;
            drop(self.tasks.spawn(proxy.clone().run().instrument(span)));
            proxy
        };
        self.proxies.entry_by_ref(command).or_insert_with(created).await
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn run(invocation: Invocation<Cli>, signals: impl Stream) -> Result<(), MuxerError> {
    const GRACE: Duration = Duration::from_secs(10);
    const CHECK: Duration = Duration::from_secs(5);
    let Invocation { args: Cli { listen, timeouts }, executable, .. } = invocation;
    let build = Binary::read(executable).await.map_err(|source| CommandError::Io { operation: CommandOperation::Executable, source })?;
    let home = dirs::home_dir().ok_or(MuxerError::Home)?;
    let listeners = rasm_http::bind(listen, PORT).await?;
    let proxies = Cache::<Command, Arc<Proxy>>::builder().build();
    let pids = {
        let proxies = proxies.clone();
        move || Vec::from_iter(proxies.iter().filter_map(|(_, proxy)| proxy.status().launch.pid).chain([process::id()]))
    };
    let bound = listeners.first().0;
    let service = Arc::new_cyclic(|daemon| Daemon {
        bound,
        home,
        timeouts,
        build,
        started: Timestamp::now(),
        proxies,
        sessions: Session::http(daemon.clone(), bound),
        memory: match metrics::process(&*global::meter_provider(), pids) {
            Ok(read) => Some(Box::new(read)),
            Err(error) => {
                tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process metrics unavailable");
                None
            }
        },
        requested: Notify::new(),
        stopping: CancellationToken::new(),
        tasks: TaskTracker::new(),
    });
    let drain = async {
        service.stopping.cancel();
        service.tasks.close();
        service.tasks.wait().await;
    };
    let snapshot = |State(daemon): State<Arc<Daemon>>| {
        let readings = daemon.memory.as_ref().map_or_default(|read| read());
        let memory = |pid: Option<u32>| readings.get(&pid?).copied();
        let servers = BTreeMap::from_iter(daemon.proxies.iter()).into_values().map(|proxy| proxy.status()).map(|status| Server { memory: memory(status.launch.pid), status });
        let own = process::id();
        ready(Json(Snapshot { pid: own, started: daemon.started, memory: memory(Some(own)), servers: servers.collect() }).into_response())
    };
    let forward = async |State(daemon): State<Arc<Daemon>>, route: Route, request: Request| {
        daemon.requested.notify_one();
        match route {
            Route::Roots => daemon.sessions.handle(request).await.map(Body::new),
            Route::Command(command) => {
                let entry = daemon.proxy(&command).await;
                let proxy = entry.value();
                let response = proxy.http.handle(request).await.map(Body::new);
                let refused = entry.is_fresh() && response.status().is_client_error() && proxy.status().starts == 0;
                OptionFuture::from(refused.then_some(async {
                    daemon.proxies.invalidate(&command).await;
                    proxy.stopping.cancel();
                }))
                .await;
                response
            }
        }
    };
    let router = Router::new().route("/", get(snapshot)).fallback(forward).with_state(service.clone());
    let round = async |()| {
        service.requested.notified().await;
        let servers = stream::iter(service.proxies.iter()).for_each_concurrent(None, async |(_, proxy)| proxy.refresh().await);
        let ((), current) = tokio::join!(servers, Binary::read(service.build.path.clone()));
        let replaced = current.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "executable unread")).is_ok_and(|current| current != service.build);
        replaced.then(|| tracing::info!("executable replaced, exiting for the service manager to start the new build"));
        replaced
    };
    let rounds = stream::once(ready(Duration::ZERO)).chain(stream::repeat(CHECK)).then(time::sleep);
    Ok(rasm_http::serve(listeners, |_| router, rounds.then(round).any(ready).map(drop), drain, signals, GRACE).await?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod command;
mod proxy;

fn main() -> ExitCode {
    rasm_cli::run(
        Program { scopes: Vec::from([env!("CARGO_CRATE_NAME"), rasm_http::TARGET, rasm_mcp::TARGET, rasm_process::TARGET].map(|scope| (scope, None))), .. },
        io::stderr,
        Identity::new(),
        |_: &Cli| Builder::new_current_thread(),
        async |invocation, signals| run(invocation, signals).await.map_err(NEVec::new),
    )
}
