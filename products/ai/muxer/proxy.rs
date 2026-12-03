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
use rasm_mcp::{Connection, Hub, Next, Remedy, resync};
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{ClientRequest, ErrorCode, Implementation, PingRequest, ProtocolVersion, ServerNotification, ServerPeerInfo, SubscribeRequestParams, SubscriptionFilter};
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, PeerRequestOptions, RunningService, serve_client_with_lifecycle_and_ct};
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

use self::relay::follow;
use self::upstream::Upstream;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Serialize, derive_more::Display, derive_more::Error)]
#[display(rename_all = "kebab-case")]
#[serde(rename_all = "kebab-case")]
pub(crate) enum RouteRefusal {
    Idle,
    CallerAmbiguous,
    InputRequired,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(crate) struct Liveness {
    pub(crate) quiet: Duration,
    pub(crate) grace: Duration,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct IdleTimeout {
    pub(crate) ratio: u32,
    pub(crate) floor: Duration,
    pub(crate) ceiling: Duration,
}

#[derive(Debug, Clone)]
pub(crate) struct Policy {
    pub(crate) client: Implementation,
    pub(crate) root: PathBuf,
    pub(crate) restart: ExponentialBuilder,
    pub(crate) handshake: Duration,
    pub(crate) liveness: Liveness,
    pub(crate) idle: IdleTimeout,
    pub(crate) silence: Duration,
}

#[derive(Debug)]
pub(crate) struct Link<R, W, C> {
    pub(crate) reader: R,
    pub(crate) writer: W,
    pub(crate) closed: C,
}

#[derive(Debug, Serialize)]
pub(crate) struct Status {
    phase: Phase,
    protocol: Option<ProtocolVersion>,
    pub(crate) starts: u32,
    failures: usize,
    cause: Option<NEVec<Cause>>,
    cost: Option<Duration>,
    calls: usize,
}

#[derive(Debug, strum::EnumDiscriminants)]
#[strum_discriminants(name(Phase), derive(Serialize), serde(rename_all = "lowercase"))]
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
struct Uplink {
    peer: Peer<RoleClient>,
    info: Arc<ServerPeerInfo>,
    start: u32,
}

impl Uplink {
    #[expect(deprecated, reason = "servers opened with initialize take resources/subscribe, which rmcp deprecates for subscriptions/listen")]
    async fn watch(&self, uri: &str, notifier: &broadcast::Sender<ServerNotification>) -> Result<(), ServiceError> {
        if self.info.protocol_version.has_initialize() {
            self.peer.subscribe(SubscribeRequestParams::new(uri)).await
        } else {
            follow(&self.peer, notifier, SubscriptionFilter::builder().resource_subscription(uri).build()).await
        }
    }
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
    fn uplink(&self) -> Option<Uplink> {
        match (&self.server, &self.info) {
            (Server::Up { peer, replacing: _ }, Some(info)) => Some(Uplink { peer: peer.clone(), info: Arc::clone(info), start: self.starts }),
            (Server::Idle { cause: _ } | Server::Starting | Server::Up { peer: _, replacing: _ } | Server::Down { cause: _ } | Server::Stopped, _) => None,
        }
    }

    const fn serves(&self, start: u32) -> bool { matches!(self.server, Server::Up { peer: _, replacing: _ }) && self.starts == start }

    fn retirement(&self, period: Duration) -> Option<Instant> {
        match (&self.server, &self.calls) {
            (Server::Up { peer: _, replacing: true }, []) => Some(self.touched),
            (Server::Up { peer: _, replacing: false }, []) => self.touched.checked_add(period),
            (Server::Idle { cause: _ } | Server::Starting | Server::Up { peer: _, replacing: _ } | Server::Down { cause: _ } | Server::Stopped, _) => None,
        }
    }

    fn admit(&mut self, caller: &Arc<Caller>) -> Option<Uplink> {
        let uplink = self.uplink()?;
        self.calls.push(Arc::clone(caller));
        Some(uplink)
    }

    fn release(&mut self, caller: &Arc<Caller>) {
        self.calls.retain(|held| !Arc::ptr_eq(held, caller));
        self.touched = Instant::now();
    }

    fn retire(&mut self, period: Duration) -> bool {
        let due = self.retirement(period).is_some_and(|at| at <= Instant::now());
        if due {
            self.server = Server::Idle { cause: None };
        }
        due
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
pub(crate) struct Exit {
    pub(crate) status: Box<str>,
    pub(crate) stderr: Vec<Box<str>>,
}

#[derive(Debug, Clone, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
pub(crate) enum Cause {
    #[error("handshake refused: {reason}")]
    Handshake { reason: Box<str> },
    #[error("unresponsive")]
    Unresponsive,
    #[error(transparent)]
    Exited(Exit),
}

#[derive(Debug, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
pub(crate) enum ProxyError {
    #[error("server down{}: {}", if *sent { ", call sent" } else { "" }, cause.iter().format(", "))]
    Down { cause: NEVec<Cause>, sent: bool },
    #[error("server connection lost")]
    Lost,
    #[error("{method} unrouted: {reason}")]
    Unrouted { method: String, reason: RouteRefusal },
    #[error("{} is no absolute directory", root.display())]
    Root { root: PathBuf },
}

impl Remedy for ProxyError {
    fn next(&self) -> Option<Next> {
        match self {
            Self::Down { cause: _, sent: _ } | Self::Lost | Self::Unrouted { method: _, reason: RouteRefusal::CallerAmbiguous } => Some(Next::Retry),
            Self::Unrouted { method: _, reason: RouteRefusal::Idle | RouteRefusal::InputRequired } | Self::Root { root: _ } => None,
        }
    }

    fn code(&self) -> ErrorCode {
        match self {
            Self::Unrouted { method: _, reason: _ } => ErrorCode::METHOD_NOT_FOUND,
            Self::Down { cause: _, sent: _ } | Self::Lost | Self::Root { root: _ } => ErrorCode::INTERNAL_ERROR,
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Proxy(Arc<Hub<Relay>>);

impl Proxy {
    // --- [LIFECYCLE]

    pub(crate) async fn new(policy: Policy) -> Self {
        let now = Instant::now();
        let state = State { server: Server::Idle { cause: None }, info: None, cost: None, starts: 0, failures: 0, calls: Vec::new(), touched: now, heard: now };
        let build = async |notifier| {
            Ok::<_, !>(Relay {
                policy,
                state: watch::Sender::new(state),
                demand: Notify::new(),
                stopping: CancellationToken::new(),
                progress: ProgressDispatcher::new(),
                notifier,
                hasher: RandomState::new(),
            })
        };
        Self(Hub::new(build).await.into_ok())
    }

    #[must_use]
    pub(crate) fn status(&self) -> Status {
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
    pub(crate) fn http(&self, bound: SocketAddr, config: StreamableHttpServerConfig) -> StreamableHttpService<Connection<Relay>, LocalSessionManager> { self.0.http(bound, Arc::default(), config) }

    pub(crate) fn replace(&self) {
        self.0.service().state.send_if_modified(|held| match &mut held.server {
            Server::Up { peer: _, replacing } => !mem::replace(replacing, true),
            Server::Idle { cause: _ } | Server::Starting | Server::Down { cause: _ } | Server::Stopped => false,
        });
    }

    pub(crate) async fn stop(&self) {
        self.0.service().stopping.cancel();
        self.0.drain().await;
    }

    pub(crate) async fn run<F, A, R, W, C>(self, mut connect: F)
    where
        F: FnMut(CancellationToken) -> A + Send,
        A: Future<Output = Result<Link<R, W, C>, Exit>> + Send,
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
        C: Future<Output = Exit> + Send + Unpin,
    {
        let relay = self.0.service();
        let mut responsive = BTreeSet::new();
        while relay.stopping.run_until_cancelled(relay.demand.notified()).await.is_some() {
            if let Err(cause) = self.serve(&mut connect, &mut responsive).await {
                self.back_off(cause).await;
            }
        }
        relay.state.send_modify(|held| held.server = Server::Stopped);
    }

    async fn serve<F, A, R, W, C>(&self, connect: &mut F, responsive: &mut BTreeSet<u64>) -> Result<(), NEVec<Cause>>
    where
        F: FnMut(CancellationToken) -> A + Send,
        A: Future<Output = Result<Link<R, W, C>, Exit>> + Send,
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
        C: Future<Output = Exit> + Send + Unpin,
    {
        let relay = self.0.service();
        let started = Instant::now();
        relay.state.send_modify(|held| {
            held.server = Server::Starting;
            held.starts = held.starts.saturating_add(1);
        });
        let restarted = relay.state.borrow().starts > 1;
        let Some(linked) = relay.stopping.run_until_cancelled(self.link(connect)).await else { return Ok(()) };
        let (running, info, mut closed) = linked?;
        let (peer, cost) = (running.peer().clone(), started.elapsed());
        let filter = SubscriptionFilter::builder().tools_list_changed().prompts_list_changed().resources_list_changed().build().supported_by(&info.capabilities);
        self.publish(&peer, &info, cost, restarted.then_some(&filter));
        let _following = (!info.protocol_version.has_initialize() && filter != SubscriptionFilter::default()).then(|| self.listen(&peer, filter));
        tracing::debug!(protocol = %info.protocol_version, ?cost, "server linked");
        let ended = tokio::select! {
            biased;
            () = relay.stopping.cancelled() => Ok(()),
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

    async fn link<F, A, R, W, C>(&self, connect: &mut F) -> Result<(RunningService<RoleClient, Upstream>, Arc<ServerPeerInfo>, C), NEVec<Cause>>
    where
        F: FnMut(CancellationToken) -> A + Send,
        A: Future<Output = Result<Link<R, W, C>, Exit>> + Send,
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
        C: Future<Output = Exit> + Send + Unpin,
    {
        let stop = CancellationToken::new();
        let Link { reader, writer, mut closed } = connect(stop.clone()).await.map_err(|exit| NEVec::new(Cause::Exited(exit)))?;
        let lifecycle =
            ClientLifecycleMode::Auto { preferred_versions: Vec::from_iter(ProtocolVersion::KNOWN_VERSIONS.iter().rev().cloned()), legacy_version: Some(ProtocolVersion::LATEST_WITH_INITIALIZE) };
        let handshake = time::timeout(self.0.service().policy.handshake, serve_client_with_lifecycle_and_ct(Upstream(Arc::clone(&self.0)), (reader, writer), lifecycle, stop.clone()));
        let refused = match select(pin!(handshake), &mut closed).await {
            Either::Left((Ok(Ok(running)), _)) => match running.peer_info() {
                Some(info) => return Ok((running, info, closed)),
                None => Report::new(&ClientInitializeError::ExpectedInitResult(None)).to_string(),
            },
            Either::Left((Ok(Err(error)), _)) => Report::new(&error).to_string(),
            Either::Left((Err(elapsed), _)) => Report::new(&elapsed).to_string(),
            Either::Right((exit, _)) => return Err(NEVec::new(Cause::Exited(exit))),
        };
        stop.cancel();
        Err(NEVec::from((Cause::Handshake { reason: refused.into() }, vec![Cause::Exited(closed.await)])))
    }

    fn publish(&self, peer: &Peer<RoleClient>, info: &Arc<ServerPeerInfo>, cost: Duration, resynced: Option<&SubscriptionFilter>) {
        let relay = self.0.service();
        relay.state.send_modify(|held| {
            held.server = Server::Up { peer: peer.clone(), replacing: false };
            held.info = Some(Arc::clone(info));
            held.cost = Some(cost);
            held.touched = Instant::now();
            held.heard = Instant::now();
        });
        resynced.into_iter().flat_map(|filter| resync(filter, [])).for_each(|notice| {
            let (Ok(_) | Err(broadcast::error::SendError(_))) = relay.notifier.send(notice);
        });
    }

    fn listen(&self, peer: &Peer<RoleClient>, filter: SubscriptionFilter) -> AbortOnDropHandle<()> {
        let (peer, notifier) = (peer.clone(), self.0.service().notifier.clone());
        let follower = async move { follow(&peer, &notifier, filter).await.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server subscription failed")) };
        AbortOnDropHandle::new(tokio::spawn(follower.in_current_span()))
    }

    async fn back_off(&self, cause: NEVec<Cause>) {
        let relay = self.0.service();
        let failures = relay.state.borrow().failures.saturating_add(1);
        let delay = relay.policy.restart.build().take(failures).last().unwrap_or_default();
        tracing::debug!({ EXCEPTION_MESSAGE } = %cause.iter().format(", "), failures, ?delay, "server down");
        relay.state.send_modify(|held| {
            held.failures = failures;
            held.server = Server::Down { cause: cause.clone() };
        });
        if relay.stopping.run_until_cancelled(time::sleep(delay)).await.is_some() {
            relay.state.send_modify(|held| held.server = Server::Idle { cause: Some(cause) });
        }
    }

    // --- [CONDITIONS]

    async fn retire(&self, cost: Duration) {
        let relay = self.0.service();
        let IdleTimeout { ratio, floor, ceiling } = relay.policy.idle;
        let period = cost.saturating_mul(ratio).clamp(floor, ceiling);
        let mut state = relay.state.subscribe();
        loop {
            let due = state.borrow_and_update().retirement(period);
            tokio::select! {
                () = time::sleep_until(due.unwrap_or_else(Instant::now)), if due.is_some() => {
                    if relay.state.send_if_modified(|held| held.retire(period)) {
                        return;
                    }
                }
                changed = state.changed() => {
                    if let Err(watch::error::RecvError { .. }) = changed {
                        return future::pending().await;
                    }
                }
            }
        }
    }

    async fn probe(&self, peer: &Peer<RoleClient>, responsive: &mut BTreeSet<u64>) {
        let relay = self.0.service();
        let Liveness { quiet, grace } = relay.policy.liveness;
        let mut state = relay.state.subscribe();
        loop {
            let waited = state.wait_for(|held| !held.calls.is_empty()).await.map(|held| held.heard);
            let due = match waited {
                Ok(heard) => heard.checked_add(quiet).map(|silent| (heard, silent)),
                Err(watch::error::RecvError { .. }) => None,
            };
            let Some((heard, silent)) = due else { return future::pending().await };
            tokio::select! {
                () = time::sleep_until(silent) => {}
                changed = state.changed() => {
                    if let Err(watch::error::RecvError { .. }) = changed {
                        return future::pending().await;
                    }
                    continue;
                }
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
                    relay.hear();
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

mod relay;
mod upstream;

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use relay::Relay;
