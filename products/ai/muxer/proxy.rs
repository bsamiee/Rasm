use core::future::ready;
use core::net::SocketAddr;
use core::time::Duration;
use std::collections::BTreeSet;
use std::error::Report;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use axum::body::Body;
use axum::extract::Request;
use axum::response::Response;
use futures::future::OptionFuture;
use futures::{StreamExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::{Connection, Hub};
use rmcp::model::{ProtocolVersion, ServerPeerInfo, SubscriptionFilter};
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use serde::Serialize;
use tokio::sync::{Notify, watch};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use self::errors::Cause;
use self::generation::Generation;
use self::relay::{Caller, Relay};
use crate::command::{Command, Launch, Timeouts};

// --- [MODELS] --------------------------------------------------------------------------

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

#[derive(Debug, strum::EnumDiscriminants)]
#[strum_discriminants(name(Phase), derive(Serialize), serde(rename_all = "lowercase"))]
enum Server {
    Idle { cause: Option<Arc<[Cause]>> },
    Starting,
    Up { uplink: Arc<Generation>, linger: Option<Duration> },
    Down { cause: Arc<[Cause]> },
    Stopped,
}

#[derive(Debug)]
enum Termination {
    Retired,
    Failed(Arc<[Cause]>),
    Stopped,
}

#[derive(Debug)]
struct State {
    server: Server = Server::Idle { cause: None },
    last: Option<(Arc<ServerPeerInfo>, Duration)> = None,
    starts: u32 = 0,
    failures: usize = 0,
    calls: Vec<Arc<Caller>> = Vec::new(),
    responsive: BTreeSet<(String, Option<String>)> = BTreeSet::new(),
    touched: Instant,
    heard: Instant,
}

impl State {
    fn serving(&self) -> Option<&Arc<Generation>> {
        match &self.server {
            Server::Up { uplink, .. } if !uplink.stopping.is_cancelled() && !uplink.peer.is_transport_closed() => Some(uplink),
            Server::Idle { .. } | Server::Starting | Server::Up { .. } | Server::Down { .. } | Server::Stopped => None,
        }
    }

    fn due(&self) -> Option<(Instant, &CancellationToken)> {
        match &self.server {
            Server::Up { uplink, linger } if self.calls.is_empty() => self.touched.checked_add(linger.unwrap_or_default()).map(|at| (at, &uplink.stopping)),
            Server::Idle { .. } | Server::Starting | Server::Up { .. } | Server::Down { .. } | Server::Stopped => None,
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Proxy {
    hub: Arc<Hub<Relay>>,
    timeouts: Timeouts,
    http: StreamableHttpService<Connection<Relay>, LocalSessionManager>,
    stopping: CancellationToken,
}

impl Proxy {
    // --- [LIFECYCLE]

    pub(crate) async fn new(command: Arc<Command>, timeouts: Timeouts, bound: SocketAddr, stopping: CancellationToken) -> Arc<Self> {
        let now = Instant::now();
        let state = State { touched: now, heard: now, .. };
        let build = async |notifier| Ok::<_, !>(Relay { command, launch: Mutex::default(), state: watch::Sender::new(state), demand: Notify::new(), notifier });
        let hub = Hub::new(build).await.into_ok();
        let http = hub.http(bound, Arc::default(), StreamableHttpServerConfig::default());
        Arc::new(Self { hub, timeouts, http, stopping })
    }

    pub(crate) fn pid(&self) -> Option<u32> { self.hub.service().launch.lock().pid }

    pub(crate) async fn respond(&self, request: Request) -> Response { self.http.handle(request).await.map(Body::new) }

    pub(crate) fn retire_unstarted(&self) -> bool {
        let retired = self.hub.service().state.send_if_modified(|held| match held.server {
            Server::Idle { .. } if held.starts == 0 => {
                held.server = Server::Stopped;
                true
            }
            Server::Idle { .. } | Server::Starting | Server::Up { .. } | Server::Down { .. } | Server::Stopped => false,
        });
        retired.then(|| self.stopping.cancel());
        retired
    }

    #[must_use]
    pub(crate) fn status(&self) -> Status {
        let relay = self.hub.service();
        let held = relay.state.borrow();
        let cause = match &held.server {
            Server::Idle { cause } => cause.clone(),
            Server::Down { cause } => Some(cause.clone()),
            Server::Starting | Server::Up { .. } | Server::Stopped => None,
        };
        Status {
            phase: Phase::from(&held.server),
            protocol: held.last.as_ref().map(|(info, _)| info.protocol_version.clone()),
            starts: held.starts,
            failures: held.failures,
            cause,
            cost: held.last.as_ref().map(|&(_, cost)| cost),
            calls: held.calls.len(),
            launch: relay.launch.get_cloned(),
        }
    }

    pub(crate) async fn refresh(&self) {
        let relay = self.hub.service();
        let running = relay.state.borrow().serving().cloned();
        let Launch { binary, search, .. } = relay.launch.get_cloned();
        let changed = OptionFuture::from(running.zip(binary).map(async |(observed, launched)| {
            relay
                .command
                .locate(search)
                .await
                .inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), program = %relay.command.program.display(), "server program unread"))
                .is_ok_and(|found| found != *launched)
                .then_some(observed)
        }))
        .await;
        let replaced = changed.flatten().is_some_and(|observed| {
            relay.state.send_if_modified(|held| match &mut held.server {
                Server::Up { uplink, linger } if Arc::ptr_eq(uplink, &observed) => linger.take().is_some(),
                Server::Idle { .. } | Server::Starting | Server::Up { .. } | Server::Down { .. } | Server::Stopped => false,
            })
        });
        replaced.then(|| tracing::info!(program = %relay.command.program.display(), "server program changed, replacement pending"));
    }

    pub(crate) async fn run(self: Arc<Self>) {
        let _stop = self.stopping.drop_guard_ref();
        let _sessions = self.http.config.cancellation_token.drop_guard_ref();
        let serving = stream::unfold(self.clone(), async |proxy| {
            let relay = proxy.hub.service();
            proxy.stopping.run_until_cancelled(relay.demand.notified()).await?;
            let (ended, waiting) = watch::channel(None);
            let served = Box::pin(Generation::run(&proxy.hub, proxy.timeouts, proxy.stopping.child_token(), waiting)).await;
            match served {
                _ if proxy.stopping.is_cancelled() => drop(ended.send_replace(Some(Termination::Stopped))),
                Ok(()) => {
                    drop(ended.send_replace(Some(Termination::Retired)));
                    relay.state.send_modify(|held| held.server = Server::Idle { cause: None });
                }
                Err(cause) => {
                    drop(ended.send_replace(Some(Termination::Failed(cause.clone()))));
                    proxy.stopping.run_until_cancelled(relay.backoff(cause)).await?;
                }
            }
            Some(((), proxy))
        })
        .for_each(ready);
        let relay = self.hub.service();
        let lists = SubscriptionFilter::builder().tools_list_changed().prompts_list_changed().resources_list_changed().build();
        tokio::join!(serving, self.stopping.run_until_cancelled(relay.follow(lists)));
        relay.state.send_modify(|held| held.server = Server::Stopped);
        self.hub.drain().await;
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod errors;
mod generation;
mod relay;
mod upstream;
