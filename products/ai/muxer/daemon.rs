use core::future::ready;
use core::net::SocketAddr;
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
use std::path::Path;
use std::process;
use std::sync::Arc;

use axum::Router;
use axum::extract::{Request, State};
use axum::response::{IntoResponse as _, Json, Response};
use axum::routing::get;
use futures::future::OptionFuture;
use futures::{Stream, StreamExt as _, stream};
use http::StatusCode;
use jiff::Timestamp;
use moka::future::Cache;
use opentelemetry::global;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_cli::command::{Invocation, InvocationError, Operation};
use rasm_mcp::http::ServeError;
use rasm_telemetry::metrics;
use serde::Serialize;
use tokio::time::{self, MissedTickBehavior};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;
use tracing::Instrument as _;

use crate::command::{Binary, Cli, Command, PORT, RequestError, Timeouts};
use crate::proxy::{Proxy, Status};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Serialize)]
struct Snapshot<'command> {
    pid: u32,
    started: Timestamp,
    memory: Option<u64>,
    servers: Vec<Server<'command>>,
}

#[derive(Debug, Serialize)]
struct Server<'command> {
    memory: Option<u64>,
    #[serde(flatten)]
    command: &'command Command,
    #[serde(flatten)]
    status: Status,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum DaemonError {
    #[error(transparent)]
    Entry(#[from] InvocationError),
    #[error(transparent)]
    Http(#[from] ServeError),
    #[error("platform names no home folder")]
    Home,
}

impl From<DaemonError> for sysexits::ExitCode {
    fn from(value: DaemonError) -> Self {
        match value {
            DaemonError::Entry(error) => error.into(),
            DaemonError::Http(error) => error.into(),
            DaemonError::Home => Self::Config,
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Daemon {
    bound: SocketAddr,
    home: Arc<Path>,
    timeouts: Timeouts,
    build: Binary,
    started: Timestamp,
    proxies: Cache<Arc<Command>, Arc<Proxy>>,
    memory: Option<Box<dyn Fn() -> BTreeMap<u32, u64> + Send + Sync>>,
    stopping: CancellationToken,
    tasks: TaskTracker,
}

impl Daemon {
    pub(crate) async fn run(invocation: Invocation<Cli>, signals: impl Stream) -> Result<(), DaemonError> {
        const GRACE: Duration = Duration::from_secs(10);
        let Invocation { args: Cli { listen, timeouts }, executable, .. } = invocation;
        let build = Binary::read(executable).await.map_err(|source| InvocationError::Io { operation: Operation::Executable, source })?;
        let home = dirs::home_dir().ok_or(DaemonError::Home)?.into();
        let listeners = rasm_mcp::http::bind(listen, PORT).await?;
        let proxies = Cache::<Arc<Command>, Arc<Proxy>>::builder().build();
        let pids = {
            let proxies = proxies.clone();
            move || Vec::from_iter(proxies.iter().filter_map(|(_, proxy)| proxy.pid()).chain([process::id()]))
        };
        let daemon = Arc::new(Self {
            bound: listeners.first().0,
            home,
            timeouts,
            build,
            started: Timestamp::now(),
            proxies,
            memory: match metrics::process(&*global::meter_provider(), pids) {
                Ok(read) => Some(Box::new(read)),
                Err(error) => {
                    tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process metrics unavailable");
                    None
                }
            },
            stopping: CancellationToken::new(),
            tasks: TaskTracker::new(),
        });
        let _stop = daemon.stopping.drop_guard_ref();
        let router = Router::new().route("/", get(Self::snapshot)).fallback(Self::forward).with_state(daemon.clone());
        rasm_mcp::http::serve(listeners, |_| router, daemon.replaced(), daemon.drain(), signals, GRACE).await?;
        Ok(())
    }

    async fn drain(&self) {
        self.stopping.cancel();
        self.tasks.close();
        self.tasks.wait().await;
    }

    async fn replaced(&self) {
        const INTERVAL: Duration = Duration::from_secs(5);
        let mut rounds = time::interval(INTERVAL);
        rounds.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let replaced = stream::poll_fn(|context| rounds.poll_tick(context).map(Some))
            .any(async |_| {
                let servers = stream::iter(self.proxies.iter()).for_each_concurrent(None, async |(_, proxy)| proxy.refresh().await);
                let ((), current) = tokio::join!(servers, Binary::read(self.build.path.clone()));
                current.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "executable unread")).is_ok_and(|current| current != self.build)
            })
            .await;
        replaced.then(|| tracing::info!("executable replaced, exiting for the service manager to start the new build"));
    }

    fn snapshot(State(daemon): State<Arc<Self>>) -> impl Future<Output = Response> {
        let readings = daemon.memory.as_ref().map_or_default(|read| read());
        let memory = |pid: Option<u32>| readings.get(&pid?).copied();
        let mut routes = Vec::from_iter(daemon.proxies.iter());
        routes.sort_unstable_by(|(left, _), (right, _)| left.cmp(right));
        let servers = routes
            .iter()
            .map(|(command, proxy)| {
                let status = proxy.status();
                Server { memory: memory(status.launch.pid), command, status }
            })
            .collect();
        let pid = process::id();
        ready(Json(Snapshot { pid, started: daemon.started, memory: memory(Some(pid)), servers }).into_response())
    }

    async fn forward(State(daemon): State<Arc<Self>>, request: Request) -> Result<Response, RequestError> {
        let command = Arc::new(Command::from_request(&request, &daemon.home)?);
        let serve = async {
            let admission = daemon.tasks.token();
            let created = async {
                let span = tracing::info_span!(parent: None, "server", program = %command.program.display(), directory = %command.directory.display());
                let proxy = Proxy::new(command.clone(), daemon.timeouts, daemon.bound, daemon.stopping.child_token()).await;
                drop(daemon.tasks.spawn(proxy.clone().run().instrument(span)));
                proxy
            };
            let entry = daemon.proxies.entry_by_ref(&command).or_insert_with(created).await;
            drop(admission);
            let proxy = entry.value();
            let response = proxy.respond(request).await;
            (entry.is_fresh() && response.status().is_client_error() && proxy.retire_unstarted()).then(|| {
                let proxies = daemon.proxies.clone();
                drop(daemon.tasks.spawn(async move { proxies.invalidate(&command).await }));
            });
            response
        };
        Ok(OptionFuture::from((!daemon.stopping.is_cancelled()).then_some(serve)).await.unwrap_or_else(|| StatusCode::SERVICE_UNAVAILABLE.into_response()))
    }
}
