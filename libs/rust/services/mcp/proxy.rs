use core::net::SocketAddr;
use core::pin::pin;
use core::time::Duration;
use core::{fmt, future, mem};
use std::collections::BTreeSet;
use std::error::Report;
use std::hash::RandomState;
use std::path::PathBuf;
use std::sync::Arc;

use backon::{BackoffBuilder as _, ExponentialBuilder};
use futures::future::{Either, select};
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{ClientRequest, Implementation, PingRequest, ProtocolVersion, ServerPeerInfo, SubscriptionFilter};
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, PeerRequestOptions, serve_client_with_lifecycle_and_ct};
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{Peer, RoleClient, RoleServer, ServiceError};
use serde::Serialize;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{Notify, broadcast, watch};
use tokio::time::{self, Instant};
use tokio_util::sync::CancellationToken;
use tokio_util::task::AbortOnDropHandle;
use tracing::Instrument as _;

use self::forward::followed;
use self::upstream::Upstream;
use crate::Connection;
use crate::shared::{Shared, list_changes, resynced};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Liveness {
    pub quiet: Duration,
    pub grace: Duration,
}

#[derive(Debug, Clone, Copy)]
pub struct IdleTimeout {
    pub ratio: u32,
    pub floor: Duration,
    pub ceiling: Duration,
}

#[derive(Debug, Clone)]
pub struct Policy {
    pub client: Implementation,
    pub root: PathBuf,
    pub restart: ExponentialBuilder,
    pub handshake: Duration,
    pub liveness: Option<Liveness>,
    pub idle: IdleTimeout,
}

#[derive(Debug)]
pub struct Link<R, W, C> {
    pub reader: R,
    pub writer: W,
    pub closed: C,
}

#[derive(Debug, Clone, Serialize)]
pub struct Status {
    pub phase: Phase,
    pub protocol: Option<ProtocolVersion>,
    pub starts: u32,
    pub failures: usize,
    pub cause: Option<NEVec<Cause>>,
    pub cost: Option<Duration>,
    pub calls: usize,
}

#[derive(Debug, strum::EnumDiscriminants)]
#[strum_discriminants(name(Phase), vis(pub), derive(Serialize), serde(rename_all = "lowercase"))]
enum Server {
    Idle { cause: Option<NEVec<Cause>> },
    Starting,
    Up { peer: Peer<RoleClient>, replacing: bool },
    Down { cause: NEVec<Cause> },
    Stopped,
}

#[derive(Debug)]
struct Caller {
    peer: Peer<RoleServer>,
    initialized: bool,
    key: u64,
}

#[derive(Debug)]
struct Served {
    peer: Peer<RoleClient>,
    info: Arc<ServerPeerInfo>,
    start: u32,
}

#[derive(Debug)]
struct State {
    server: Server,
    info: Option<Arc<ServerPeerInfo>>,
    cost: Option<Duration>,
    starts: u32,
    failures: usize,
    calls: Vec<Arc<Caller>>,
    touched: Instant,
    heard: Instant,
}

impl State {
    fn served(&self) -> Option<Served> {
        match (&self.server, &self.info) {
            (Server::Up { peer, replacing: _ }, Some(info)) => Some(Served { peer: peer.clone(), info: Arc::clone(info), start: self.starts }),
            (Server::Idle { cause: _ } | Server::Starting | Server::Up { peer: _, replacing: _ } | Server::Down { cause: _ } | Server::Stopped, _) => None,
        }
    }

    const fn serves(&self, start: u32) -> bool { matches!(self.server, Server::Up { peer: _, replacing: _ }) && self.starts == start }

    fn admit(&mut self, caller: &Arc<Caller>) -> Option<Served> {
        let served = self.served()?;
        self.calls.push(Arc::clone(caller));
        Some(served)
    }

    fn release(&mut self, caller: &Arc<Caller>) {
        self.calls.retain(|held| !Arc::ptr_eq(held, caller));
        self.touched = Instant::now();
    }

    fn retire(&mut self, period: Duration) -> bool {
        let due = self.touched.checked_add(period).is_some_and(|at| at <= Instant::now());
        let retiring = self.calls.is_empty() && matches!(self.server, Server::Up { peer: _, replacing } if replacing || due);
        if retiring {
            self.server = Server::Idle { cause: None };
        }
        retiring
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, thiserror::Error)]
#[error("{status}{}", fmt::from_fn(|formatter| match stderr {
    [] => Ok(()),
    [line] => write!(formatter, "\nstderr: {line}"),
    lines => {
        formatter.write_str("\nstderr:")?;
        lines.iter().try_for_each(|line| write!(formatter, "\n  {line}"))
    }
}))]
pub struct Exit {
    pub status: Box<str>,
    pub stderr: Vec<Box<str>>,
}

#[derive(Debug, Clone, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
pub enum Cause {
    #[error("handshake refused: {reason}")]
    Handshake { reason: Box<str> },
    #[error("unresponsive")]
    Unresponsive,
    #[error("{0}")]
    Exited(Exit),
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Proxy(Arc<Shared<Forward>>);

impl Proxy {
    // --- [LIFECYCLE]

    pub async fn new(policy: Policy) -> Self {
        const NOTICES: usize = 16;
        let now = Instant::now();
        let state = State { server: Server::Idle { cause: None }, info: None, cost: None, starts: 0, failures: 0, calls: Vec::new(), touched: now, heard: now };
        let built = async |notifier| {
            Ok::<_, !>(Forward {
                policy,
                state: watch::Sender::new(state),
                demand: Notify::new(),
                stopping: CancellationToken::new(),
                progress: ProgressDispatcher::new(),
                notifier,
                hasher: RandomState::new(),
            })
        };
        Self(Shared::new(NOTICES, built).await.into_ok())
    }

    #[must_use]
    pub fn status(&self) -> Status {
        let held = self.0.service().state.borrow();
        let cause = match &held.server {
            Server::Idle { cause } => cause.clone(),
            Server::Down { cause } => Some(cause.clone()),
            Server::Starting | Server::Up { peer: _, replacing: _ } | Server::Stopped => None,
        };
        let protocol = held.info.as_ref().map(|info| info.protocol_version.clone());
        Status { phase: Phase::from(&held.server), protocol, starts: held.starts, failures: held.failures, cause, cost: held.cost, calls: held.calls.len() }
    }

    #[must_use]
    pub fn http(&self, bound: SocketAddr, config: StreamableHttpServerConfig) -> StreamableHttpService<Connection<Forward>, LocalSessionManager> { self.0.http(bound, Arc::default(), config) }

    pub fn replace(&self) {
        self.0.service().state.send_if_modified(|held| match &mut held.server {
            Server::Up { peer: _, replacing } => !mem::replace(replacing, true),
            Server::Idle { cause: _ } | Server::Starting | Server::Down { cause: _ } | Server::Stopped => false,
        });
    }

    pub async fn stop(&self) {
        self.0.service().stopping.cancel();
        self.0.drain().await;
    }

    pub async fn run<F, A, R, W, C>(self, mut connect: F)
    where
        F: FnMut(CancellationToken) -> A + Send,
        A: Future<Output = Result<Link<R, W, C>, Exit>> + Send,
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
        C: Future<Output = Exit> + Send + Unpin,
    {
        let forward = self.0.service();
        let mut responsive = BTreeSet::new();
        while forward.stopping.run_until_cancelled(forward.demand.notified()).await.is_some() {
            if let Err(cause) = self.serve(&mut connect, &mut responsive).await {
                self.back_off(cause).await;
            }
        }
        forward.state.send_modify(|held| held.server = Server::Stopped);
    }

    async fn serve<F, A, R, W, C>(&self, connect: &mut F, responsive: &mut BTreeSet<u64>) -> Result<(), NEVec<Cause>>
    where
        F: FnMut(CancellationToken) -> A + Send,
        A: Future<Output = Result<Link<R, W, C>, Exit>> + Send,
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
        C: Future<Output = Exit> + Send + Unpin,
    {
        let forward = self.0.service();
        let started = Instant::now();
        let stop = CancellationToken::new();
        forward.state.send_modify(|held| {
            held.server = Server::Starting;
            held.starts = held.starts.saturating_add(1);
        });
        let restarted = forward.state.borrow().starts > 1;
        let linking = async {
            let Link { reader, writer, mut closed } = connect(stop.clone()).await.map_err(|exit| NEVec::new(Cause::Exited(exit)))?;
            let lifecycle =
                ClientLifecycleMode::Auto { preferred_versions: Vec::from_iter(ProtocolVersion::KNOWN_VERSIONS.iter().rev().cloned()), legacy_version: Some(ProtocolVersion::LATEST_WITH_INITIALIZE) };
            let handshake = time::timeout(forward.policy.handshake, serve_client_with_lifecycle_and_ct(Upstream(Arc::clone(&self.0)), (reader, writer), lifecycle, stop.clone()));
            let refused = match select(pin!(handshake), &mut closed).await {
                Either::Left((Ok(Ok(running)), _)) => match running.peer().peer_info() {
                    Some(info) => return Ok((running, info, closed)),
                    None => Report::new(&ClientInitializeError::ExpectedInitResult(None)).to_string(),
                },
                Either::Left((Ok(Err(error)), _)) => Report::new(&error).to_string(),
                Either::Left((Err(elapsed), _)) => Report::new(&elapsed).to_string(),
                Either::Right((exit, _)) => return Err(NEVec::new(Cause::Exited(exit))),
            };
            stop.cancel();
            Err(NEVec::from((Cause::Handshake { reason: refused.into() }, vec![Cause::Exited(closed.await)])))
        };
        let Some(linked) = forward.stopping.run_until_cancelled(linking).await else { return Ok(()) };
        let (running, info, mut closed) = linked?;
        let peer = running.peer().clone();
        let cost = started.elapsed();
        let filter = list_changes(&info.capabilities);
        forward.state.send_modify(|held| {
            held.server = Server::Up { peer: peer.clone(), replacing: false };
            held.info = Some(Arc::clone(&info));
            held.cost = Some(cost);
            held.touched = Instant::now();
            held.heard = Instant::now();
        });
        if restarted {
            resynced(&filter, []).for_each(|notice| {
                let (Ok(_) | Err(broadcast::error::SendError(_))) = forward.notifier.send(notice);
            });
        }
        let _following = (!info.protocol_version.has_initialize() && filter != SubscriptionFilter::default()).then(|| {
            let peer = peer.clone();
            let notifier = forward.notifier.clone();
            let followed = async move { followed(&peer, &notifier, filter).await.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server subscription failed")) };
            AbortOnDropHandle::new(tokio::spawn(followed.in_current_span()))
        });
        tracing::debug!(protocol = %info.protocol_version, ?cost, "server linked");
        let ended = tokio::select! {
            biased;
            () = forward.stopping.cancelled() => Ok(()),
            exit = &mut closed => Err(NEVec::new(Cause::Exited(exit))),
            quit = running.waiting() => {
                tracing::debug!(?quit, "server link ended");
                Err(NEVec::new(Cause::Exited((&mut closed).await)))
            }
            () = self.retire(cost) => Ok(()),
            () = self.probe(&peer, responsive) => Err(NEVec::from((Cause::Unresponsive, vec![Cause::Exited((&mut closed).await)]))),
        };
        if ended.is_ok() {
            let exit = closed.await;
            tracing::debug!(exit = %Report::new(&exit), "server stopped");
        }
        ended
    }

    async fn back_off(&self, cause: NEVec<Cause>) {
        let forward = self.0.service();
        let failures = forward.state.borrow().failures.saturating_add(1);
        let delay = forward.policy.restart.build().take(failures).last().unwrap_or_default();
        tracing::debug!({ EXCEPTION_MESSAGE } = %cause.iter().format(", "), failures, ?delay, "server down");
        forward.state.send_modify(|held| {
            held.failures = failures;
            held.server = Server::Down { cause: cause.clone() };
        });
        if forward.stopping.run_until_cancelled(time::sleep(delay)).await.is_some() {
            forward.state.send_modify(|held| held.server = Server::Idle { cause: Some(cause) });
        }
    }

    // --- [CONDITIONS]

    async fn retire(&self, cost: Duration) {
        let forward = self.0.service();
        let IdleTimeout { ratio, floor, ceiling } = forward.policy.idle;
        let period = cost.saturating_mul(ratio).max(floor).min(ceiling);
        let mut state = forward.state.subscribe();
        loop {
            if forward.state.send_if_modified(|held| held.retire(period)) {
                return;
            }
            let due = {
                let held = state.borrow();
                held.calls.is_empty().then_some(held.touched).and_then(|touched| touched.checked_add(period))
            };
            let changed = tokio::select! {
                () = time::sleep_until(due.unwrap_or_else(Instant::now)), if due.is_some() => Ok(()),
                changed = state.changed() => changed,
            };
            if let Err(watch::error::RecvError { .. }) = changed {
                return future::pending().await;
            }
        }
    }

    async fn probe(&self, peer: &Peer<RoleClient>, responsive: &mut BTreeSet<u64>) {
        let forward = self.0.service();
        let Some(Liveness { quiet, grace }) = forward.policy.liveness else { return future::pending().await };
        let mut state = forward.state.subscribe();
        loop {
            let waited = state.wait_for(|held| !held.calls.is_empty()).await.map(|held| held.heard);
            let due = match waited {
                Ok(heard) => heard.checked_add(quiet).map(|silent| (heard, silent)),
                Err(watch::error::RecvError { .. }) => None,
            };
            let Some((heard, silent)) = due else { return future::pending().await };
            let changed = tokio::select! {
                () = time::sleep_until(silent) => false,
                changed = state.changed() => match changed {
                    Ok(()) => true,
                    Err(watch::error::RecvError { .. }) => return future::pending().await,
                },
            };
            if changed {
                continue;
            }
            let (waiting, latest) = {
                let held = state.borrow();
                (BTreeSet::from_iter(held.calls.iter().map(|caller| caller.key)), held.heard)
            };
            if waiting.is_empty() || latest > heard {
                continue;
            }
            let pinged = async { peer.send_request_with_option(ClientRequest::PingRequest(PingRequest::default()), PeerRequestOptions::with_timeout(grace)).await?.await_response().await };
            match pinged.await {
                Ok(_) | Err(ServiceError::McpError(_)) => {
                    responsive.extend(waiting);
                    forward.hear();
                }
                Err(unanswered) if waiting.is_subset(responsive) => {
                    tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&unanswered), "server probe unanswered, server halted");
                    return;
                }
                Err(unanswered) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&unanswered), "server probe unanswered"),
            }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod forward;
mod upstream;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use forward::Forward;
