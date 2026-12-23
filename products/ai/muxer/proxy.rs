use core::net::SocketAddr;
use core::time::Duration;
use core::{iter, mem};
use std::error::Report;
use std::sync::Arc;

use axum::body::Body;
use axum::extract::Request;
use axum::response::Response;
use backon::{BackoffBuilder as _, ExponentialBuilder};
use futures::future::OptionFuture;
use itertools::Itertools as _;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::{Connection, Hub};
use rmcp::model::{ProtocolVersion, ServerPeerInfo, SubscriptionFilter};
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use serde::Serialize;
use tokio::sync::watch;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use self::errors::Cause;
use self::generation::Generation;
use self::relay::Relay;
use crate::command::{Command, Launch, Timeouts};

// --- [MODULES] -------------------------------------------------------------------------

mod errors;
mod generation;
mod relay;
mod upstream;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
enum Route {
    Idle,
    Active(Arc<Generation>),
    Down { retry_at: Instant, cause: Arc<[Cause]> },
    Stopped,
}

impl Route {
    fn backoff(cause: Arc<[Cause]>, failures: usize) -> Self {
        const CEILING: Duration = Duration::from_mins(5);
        const RESTART: ExponentialBuilder = ExponentialBuilder::new().with_min_delay(Duration::from_secs(1)).with_max_delay(CEILING).without_max_times();
        let delay = RESTART.build().enumerate().find_map(|(attempt, delay)| (attempt == failures || delay == CEILING).then_some(delay)).unwrap_or(CEILING);
        tracing::debug!({ EXCEPTION_MESSAGE } = %cause.iter().format(", "), failures, ?delay, "server down");
        Self::Down { retry_at: Instant::now() + delay, cause }
    }

    const fn active(&self) -> Option<&Arc<Generation>> {
        match self {
            Self::Active(generation) => Some(generation),
            Self::Idle | Self::Down { .. } | Self::Stopped => None,
        }
    }
}

#[derive(Debug)]
struct State {
    route: Route = Route::Idle,

    last: Option<(Arc<ServerPeerInfo>, Duration)> = None,
    launch: Launch,
    starts: u32 = 0,
    failures: usize = 0,

    draining: Vec<Arc<Generation>> = Vec::new(),
}

impl State {
    fn generations(&self) -> impl Iterator<Item = &Generation> { iter::chain(self.route.active(), &self.draining).map(Arc::as_ref) }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "lowercase")]
enum Phase {
    Idle,
    Starting,
    Up,
    Draining,
    Down,
    Stopped,
}

#[derive(Debug, Serialize)]
pub(crate) struct Status {
    phase: Phase,
    protocol: Option<ProtocolVersion>,

    starts: u32,
    failures: usize,
    cause: Option<Arc<[Cause]>>,
    cost: Option<Duration>,
    calls: usize,
    #[serde(flatten)]
    pub(crate) launch: Launch,
}

pub(crate) struct Proxy {
    hub: Arc<Hub<Relay>>,
    http: StreamableHttpService<Connection<Relay>, LocalSessionManager>,
}

impl Proxy {
    pub(crate) async fn new(command: Arc<Command>, timeouts: Timeouts, bound: SocketAddr, stopping: CancellationToken) -> Arc<Self> {
        let hub = Hub::new(async |notifier| Ok::<_, !>(Relay { command, timeouts, stopping, tasks: TaskTracker::new(), state: watch::Sender::new(State { launch: Launch::default(), .. }), notifier }))
            .await
            .into_ok();
        let http = hub.http(bound, Arc::default(), StreamableHttpServerConfig::default());
        Arc::new(Self { hub, http })
    }

    pub(crate) async fn run(self: Arc<Self>) {
        let relay = self.hub.service();
        let _sessions = self.http.config.cancellation_token.drop_guard_ref();
        let _stop = relay.stopping.drop_guard_ref();
        let lists = SubscriptionFilter::builder().tools_list_changed().prompts_list_changed().resources_list_changed().build();
        relay.stopping.run_until_cancelled(relay.follow(lists)).await;

        relay.state.send_modify(|held| {
            held.draining.extend(match mem::replace(&mut held.route, Route::Stopped) {
                Route::Active(generation) => Some(generation),
                Route::Idle | Route::Down { .. } | Route::Stopped => None,
            });
        });
        relay.tasks.close();
        relay.tasks.wait().await;
        self.hub.drain().await;
    }

    pub(crate) async fn refresh(&self) {
        let relay = self.hub.service();
        let observed = relay.state.borrow().route.active().filter(|generation| generation.available()).and_then(|generation| {
            let launch = generation.launch.lock();
            launch.binary.clone().map(|binary| (generation.clone(), binary, launch.search.clone()))
        });
        OptionFuture::from(observed.map(async |(generation, launched, search)| {
            let changed =
                relay.command.locate(search).await.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "server program unread")).is_ok_and(|found| found != *launched);
            let replaced = relay.state.send_if_modified(|held| match &held.route {
                Route::Active(current) if changed && Arc::ptr_eq(current, &generation) => {
                    generation.retire();
                    held.draining.push(generation);
                    held.route = Route::Idle;
                    true
                }
                Route::Idle | Route::Active(_) | Route::Down { .. } | Route::Stopped => false,
            });
            replaced.then(|| tracing::info!(program = %relay.command.program.display(), "server program changed, draining old process"));
        }))
        .await;
    }

    pub(crate) fn retire_unstarted(&self) -> bool {
        let relay = self.hub.service();
        relay.state.send_if_modified(|held| match held.route {
            Route::Idle if held.starts == 0 => {
                held.route = Route::Stopped;
                relay.stopping.cancel();
                true
            }
            Route::Idle | Route::Active(_) | Route::Down { .. } | Route::Stopped => false,
        })
    }

    pub(crate) async fn respond(&self, request: Request) -> Response { self.http.handle(request).await.map(Body::new) }

    pub(crate) fn pids(&self, pids: &mut Vec<u32>) { pids.extend(self.hub.service().state.borrow().generations().filter_map(|generation| generation.launch.lock().pid)); }

    pub(crate) fn status(&self) -> Status {
        let held = self.hub.service().state.borrow();
        let (phase, cause, launch) = match &held.route {
            Route::Active(generation) => {
                let phase = match generation.ready.get() {
                    Some(_) if generation.available() => Phase::Up,
                    Some(_) => Phase::Draining,
                    None => Phase::Starting,
                };
                (phase, None, generation.launch.lock().clone())
            }
            Route::Down { retry_at, cause } if *retry_at > Instant::now() => (Phase::Down, Some(cause.clone()), held.launch.clone()),
            Route::Down { cause, .. } => (Phase::Idle, Some(cause.clone()), held.launch.clone()),
            Route::Idle => (Phase::Idle, None, held.launch.clone()),
            Route::Stopped => (Phase::Stopped, None, held.launch.clone()),
        };
        Status {
            phase,
            protocol: held.last.as_ref().map(|(info, _)| info.protocol_version.clone()),
            starts: held.starts,
            failures: held.failures,
            cause,
            cost: held.last.as_ref().map(|&(_, cost)| cost),
            calls: held.generations().map(|generation| generation.activity.borrow().callers.len()).sum(),
            launch,
        }
    }
}
