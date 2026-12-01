use core::mem::{self, DropGuard};
#[cfg(feature = "http")]
use core::net::SocketAddr;
use core::pin::{Pin, pin};
use core::time::Duration;
use core::{fmt, future};
use std::collections::{BTreeMap, BTreeSet};
use std::error::Report;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use backon::{BackoffBuilder as _, ExponentialBuilder};
use futures::future::{Either, select};
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{ClientRequest, DiscoverRequest, DiscoverRequestParams, Implementation, PingRequest, ProtocolVersion, ServerNotification, ServerPeerInfo};
use rmcp::service::{ClientLifecycleMode, RunningService, serve_client_with_lifecycle_and_ct};
#[cfg(feature = "http")]
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
#[cfg(feature = "http")]
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{Peer, RoleClient, RoleServer};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{Notify, broadcast, watch};
use tokio::time::{self, Instant};
use tokio_util::sync::CancellationToken;
use tokio_util::task::AbortOnDropHandle;

use self::forward::followed;
use self::upstream::Upstream;
#[cfg(feature = "http")]
use crate::Connection;
use crate::McpError;
use crate::shared::{Shared, list_changes, resynced};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Default, Serialize, Deserialize, derive_more::Display)]
#[display(rename_all = "lowercase")]
#[serde(rename_all = "lowercase")]
pub enum Phase {
    #[default]
    Idle,
    Starting,
    Up,
    Down,
    Stopped,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NOTICES: usize = 16;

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

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Key {
    method: Box<str>,
    target: Option<Box<str>>,
}

impl From<&ClientRequest> for Key {
    fn from(value: &ClientRequest) -> Self {
        let target = match value {
            ClientRequest::CallToolRequest(call) => Some(&*call.params.name),
            ClientRequest::GetPromptRequest(prompt) => Some(prompt.params.name.as_str()),
            ClientRequest::ReadResourceRequest(read) => Some(read.params.uri.as_str()),
            ClientRequest::PingRequest(_)
            | ClientRequest::InitializeRequest(_)
            | ClientRequest::DiscoverRequest(_)
            | ClientRequest::CompleteRequest(_)
            | ClientRequest::SetLevelRequest(_)
            | ClientRequest::ListPromptsRequest(_)
            | ClientRequest::ListResourcesRequest(_)
            | ClientRequest::ListResourceTemplatesRequest(_)
            | ClientRequest::SubscriptionsListenRequest(_)
            | ClientRequest::SubscribeRequest(_)
            | ClientRequest::UnsubscribeRequest(_)
            | ClientRequest::ListToolsRequest(_)
            | ClientRequest::GetTaskRequest(_)
            | ClientRequest::UpdateTaskRequest(_)
            | ClientRequest::CancelTaskRequest(_)
            | ClientRequest::ListSkillsRequest(_)
            | ClientRequest::GetSkillRequest(_)
            | ClientRequest::ReadResourceDirectoryRequest(_)
            | ClientRequest::CustomRequest(_)
            | _ => None,
        };
        Self { method: value.method().into(), target: target.map(Box::from) }
    }
}

#[derive(Debug, Clone)]
struct Caller {
    peer: Peer<RoleServer>,
    initialized: bool,
    key: Key,
}

#[derive(Debug)]
struct Calls {
    waiting: BTreeMap<u64, Caller>,
    next: u64,
    touched: Instant,
    heard: Instant,
}

#[derive(Debug, Clone)]
struct Served {
    peer: Peer<RoleClient>,
    info: Arc<ServerPeerInfo>,
}

#[derive(Debug, Clone, Default)]
enum Reach {
    #[default]
    Absent,
    Starting,
    Served(Served),
    Refused {
        cause: NEVec<Cause>,
        until: Instant,
    },
    Stopped,
}

#[derive(Debug, Clone, Default)]
struct State {
    reach: Reach,
    known: Option<Arc<ServerPeerInfo>>,
    starts: u32,
    failures: usize,
    cost: Option<Duration>,
    replacing: bool,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, thiserror::Error)]
#[error("{status}{}", fmt::from_fn(|formatter| match stderr.as_slice() {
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, thiserror::Error)]
#[serde(tag = "_tag")]
pub enum Cause {
    #[error("handshake refused: {reason}")]
    Handshake { reason: Box<str> },
    #[error("unresponsive")]
    Unresponsive,
    #[error("{0}")]
    Exited(Exit),
}

#[derive(Debug)]
enum Ended {
    Stopping,
    Idle,
    Replaced,
    Failed(NEVec<Cause>),
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
struct Inner {
    policy: Policy,
    state: watch::Sender<State>,
    calls: watch::Sender<Calls>,
    demand: Notify,
    stopping: CancellationToken,
    responsive: Mutex<BTreeSet<Key>>,
    progress: ProgressDispatcher,
}

impl Inner {
    async fn ready(&self) -> Result<Served, McpError> {
        let mut state = self.state.subscribe();
        loop {
            let decided = match &state.borrow_and_update().reach {
                Reach::Served(served) => Some(Ok(served.clone())),
                Reach::Refused { cause, until } if Instant::now() < *until => Some(Err(McpError::Down { cause: cause.clone(), sent: false })),
                Reach::Stopped => Some(Err(McpError::Stopping)),
                Reach::Absent | Reach::Starting | Reach::Refused { cause: _, until: _ } => None,
            };
            if let Some(decided) = decided {
                return decided;
            }
            self.demand.notify_one();
            state.changed().await.map_err(|watch::error::RecvError { .. }| McpError::Stopping)?;
        }
    }

    async fn info(&self) -> Result<Arc<ServerPeerInfo>, McpError> {
        let known = self.state.borrow().known.clone();
        match known {
            Some(info) => Ok(info),
            None => self.ready().await.map(|served| served.info),
        }
    }

    async fn linked(&self) -> Option<Served> {
        let reached = self.state.subscribe().wait_for(|state| matches!(state.reach, Reach::Served(_) | Reach::Stopped)).await.map(|state| state.reach.clone());
        match reached {
            Ok(Reach::Served(served)) => Some(served),
            Ok(Reach::Absent | Reach::Starting | Reach::Refused { cause: _, until: _ } | Reach::Stopped) | Err(watch::error::RecvError { .. }) => None,
        }
    }

    async fn left(&self, info: &Arc<ServerPeerInfo>) -> Reach {
        let linked = |state: &State| matches!(&state.reach, Reach::Served(served) if Arc::ptr_eq(&served.info, info));
        self.state.subscribe().wait_for(|state| !linked(state)).await.map_or(Reach::Stopped, |state| state.reach.clone())
    }

    async fn refusal(&self, info: &Arc<ServerPeerInfo>) -> McpError {
        match self.left(info).await {
            Reach::Refused { cause, until: _ } => McpError::Down { cause, sent: true },
            Reach::Stopped => McpError::Stopping,
            Reach::Absent | Reach::Starting | Reach::Served(_) => McpError::Lost,
        }
    }

    fn begin(&self, caller: Caller) -> DropGuard<u64, impl FnOnce(u64) + use<>> {
        let mut issued = 0;
        self.calls.send_modify(|calls| {
            issued = calls.next;
            calls.next = calls.next.saturating_add(1);
            calls.touched = Instant::now();
            calls.waiting.insert(issued, caller);
        });
        let calls = self.calls.clone();
        DropGuard::new(issued, move |issued| {
            calls.send_modify(|held| {
                held.waiting.remove(&issued);
                held.touched = Instant::now();
            });
        })
    }

    fn hear(&self) {
        self.calls.send_if_modified(|calls| {
            calls.heard = Instant::now();
            false
        });
    }

    fn succeed(&self) { self.state.send_if_modified(|state| mem::replace(&mut state.failures, 0) > 0); }

    fn callers(&self) -> Vec<Caller> { Vec::from_iter(self.calls.borrow().waiting.values().cloned()) }
}

#[derive(Debug, Clone)]
pub struct Proxy {
    inner: Arc<Inner>,
    shared: Arc<Shared<Forward>>,
    upstream: Upstream,
}

impl Proxy {
    // --- [LIFECYCLE]

    pub async fn new(policy: Policy) -> Self {
        let now = Instant::now();
        let inner = Arc::new(Inner {
            policy,
            state: watch::Sender::default(),
            calls: watch::Sender::new(Calls { waiting: BTreeMap::new(), next: 0, touched: now, heard: now }),
            demand: Notify::new(),
            stopping: CancellationToken::new(),
            responsive: Mutex::default(),
            progress: ProgressDispatcher::new(),
        });
        let shared = Shared::new(NOTICES, async |notifier: broadcast::Sender<ServerNotification>| Ok::<_, !>(Forward::new(Arc::clone(&inner), notifier))).await.into_ok();
        let upstream = Upstream::new(Arc::clone(&inner), shared.service().notifier());
        Self { inner, shared, upstream }
    }

    #[must_use]
    pub fn status(&self) -> Status {
        let held = self.inner.state.borrow();
        let (phase, cause) = match &held.reach {
            Reach::Absent => (Phase::Idle, None),
            Reach::Starting => (Phase::Starting, None),
            Reach::Served(_) => (Phase::Up, None),
            Reach::Refused { cause, until } if Instant::now() < *until => (Phase::Down, Some(cause.clone())),
            Reach::Refused { cause, until: _ } => (Phase::Idle, Some(cause.clone())),
            Reach::Stopped => (Phase::Stopped, None),
        };
        let protocol = held.known.as_ref().map(|info| info.protocol_version.clone());
        Status { phase, protocol, starts: held.starts, failures: held.failures, cause, cost: held.cost, calls: self.inner.calls.borrow().waiting.len() }
    }

    #[cfg(feature = "http")]
    #[must_use]
    pub fn http(&self, bound: SocketAddr, config: StreamableHttpServerConfig) -> StreamableHttpService<Connection<Forward>, LocalSessionManager> { self.shared.http(bound, Arc::default(), config) }

    pub fn replace(&self) { self.inner.state.send_if_modified(|state| matches!(state.reach, Reach::Served(_)) && !mem::replace(&mut state.replacing, true)); }

    pub async fn stop(&self) {
        self.inner.stopping.cancel();
        self.shared.drain().await;
        if let Err(error) = self.inner.state.subscribe().wait_for(|state| matches!(state.reach, Reach::Stopped)).await {
            tracing::trace!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server lifecycle ended");
        }
    }

    pub async fn run<F, A, R, W, C>(self, mut connect: F)
    where
        F: FnMut(CancellationToken) -> A + Send,
        A: Future<Output = Result<Link<R, W, C>, Exit>> + Send,
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
        C: Future<Output = Exit> + Send,
    {
        while self.inner.stopping.run_until_cancelled(self.inner.demand.notified()).await.is_some() {
            let backing = matches!(self.inner.state.borrow().reach, Reach::Refused { cause: _, until } if Instant::now() < until);
            if !backing {
                let ended = self.serve(&mut connect).await;
                self.settle(ended);
            }
        }
        self.inner.state.send_modify(|state| state.reach = Reach::Stopped);
    }

    async fn link<F, A, R, W, C>(&self, connect: &mut F, stop: &CancellationToken) -> Result<(RunningService<RoleClient, Upstream>, Arc<ServerPeerInfo>, Pin<Box<C>>), NEVec<Cause>>
    where
        F: FnMut(CancellationToken) -> A + Send,
        A: Future<Output = Result<Link<R, W, C>, Exit>> + Send,
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
        C: Future<Output = Exit> + Send,
    {
        let Link { reader, writer, closed } = connect(stop.clone()).await.map_err(|exit| NEVec::new(Cause::Exited(exit)))?;
        let mut closed = Box::pin(closed);
        let lifecycle = ClientLifecycleMode::Auto { preferred_versions: vec![ProtocolVersion::LATEST], legacy_version: Some(ProtocolVersion::LATEST_WITH_INITIALIZE) };
        let linking = time::timeout(self.inner.policy.handshake, serve_client_with_lifecycle_and_ct(self.upstream.clone(), (reader, writer), lifecycle, stop.child_token()));
        let reason = match select(pin!(linking), closed.as_mut()).await {
            Either::Left((Ok(Ok(running)), _)) => match running.peer().peer_info() {
                Some(info) => return Ok((running, info, closed)),
                None => "server named no protocol".to_owned(),
            },
            Either::Left((Ok(Err(error)), _)) => Report::new(&error).to_string(),
            Either::Left((Err(elapsed), _)) => Report::new(&elapsed).to_string(),
            Either::Right((exit, _)) => return Err(NEVec::new(Cause::Exited(exit))),
        };
        stop.cancel();
        Err(NEVec::from((Cause::Handshake { reason: reason.into() }, vec![Cause::Exited(closed.await)])))
    }

    async fn serve<F, A, R, W, C>(&self, connect: &mut F) -> Ended
    where
        F: FnMut(CancellationToken) -> A + Send,
        A: Future<Output = Result<Link<R, W, C>, Exit>> + Send,
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
        C: Future<Output = Exit> + Send,
    {
        let (stop, started) = (CancellationToken::new(), Instant::now());
        self.inner.state.send_modify(|state| (state.reach, state.starts, state.replacing) = (Reach::Starting, state.starts.saturating_add(1), false));
        let (running, info, mut closed) = match self.inner.stopping.run_until_cancelled(self.link(connect, &stop)).await {
            Some(Ok(linked)) => linked,
            Some(Err(cause)) => return Ended::Failed(cause),
            None => return Ended::Stopping,
        };
        let (peer, cost) = (running.peer().clone(), started.elapsed());
        let (notifier, restarted) = (self.shared.service().notifier(), self.inner.state.borrow().starts > 1);
        let following = (!info.protocol_version.has_initialize()).then(|| AbortOnDropHandle::new(tokio::spawn(followed(peer.clone(), notifier.clone(), list_changes(&info.capabilities)))));
        self.inner.state.send_modify(|state| (state.reach, state.known, state.cost) = (Reach::Served(Served { peer: peer.clone(), info: Arc::clone(&info) }), Some(Arc::clone(&info)), Some(cost)));
        if restarted {
            resynced(&list_changes(&info.capabilities), []).for_each(|notice| drop(notifier.send(notice)));
        }
        tracing::debug!(protocol = %info.protocol_version, ?cost, "server linked");
        let ended = tokio::select! {
            biased;
            () = self.inner.stopping.cancelled() => Ended::Stopping,
            exit = closed.as_mut() => Ended::Failed(NEVec::new(Cause::Exited(exit))),
            quit = running.waiting() => {
                tracing::debug!(?quit, "server link ended");
                Ended::Failed(NEVec::new(Cause::Exited(closed.as_mut().await)))
            }
            () = self.idle(cost) => Ended::Idle,
            () = self.quiesce() => Ended::Replaced,
            () = self.probe(&peer, info.protocol_version.has_initialize()) => {
                stop.cancel();
                Ended::Failed(NEVec::from((Cause::Unresponsive, vec![Cause::Exited(closed.as_mut().await)])))
            }
        };
        drop(following);
        match ended {
            Ended::Failed(cause) => Ended::Failed(cause),
            settled @ (Ended::Stopping | Ended::Idle | Ended::Replaced) => {
                self.inner.state.send_modify(|state| state.reach = Reach::Absent);
                stop.cancel();
                let exit = closed.await;
                tracing::debug!(exit = %Report::new(&exit), "server stopped");
                settled
            }
        }
    }

    fn settle(&self, ended: Ended) {
        let restart = &self.inner.policy.restart;
        self.inner.state.send_modify(|state| match ended {
            Ended::Stopping => state.reach = Reach::Stopped,
            Ended::Idle | Ended::Replaced => state.reach = Reach::Absent,
            Ended::Failed(cause) => {
                state.failures = state.failures.saturating_add(1);
                let delay = restart.build().take(state.failures).last().unwrap_or_default();
                tracing::debug!({ EXCEPTION_MESSAGE } = %cause.iter().format(", "), failures = state.failures, ?delay, "server down");
                state.reach = Reach::Refused { cause, until: Instant::now().checked_add(delay).unwrap_or_else(Instant::now) };
            }
        });
    }

    // --- [CONDITIONS]

    async fn idle(&self, cost: Duration) {
        let IdleTimeout { ratio, floor, ceiling } = self.inner.policy.idle;
        let period = cost.saturating_mul(ratio).max(floor).min(ceiling);
        let mut calls = self.inner.calls.subscribe();
        loop {
            let Ok(touched) = calls.wait_for(|held| held.waiting.is_empty()).await.map(|held| held.touched) else { return future::pending().await };
            if let Err(time::error::Elapsed { .. }) = time::timeout_at(touched.checked_add(period).unwrap_or(touched), calls.changed()).await {
                return;
            }
        }
    }

    async fn quiesce(&self) {
        let (mut state, mut calls) = (self.inner.state.subscribe(), self.inner.calls.subscribe());
        loop {
            let (replacing, quiet) = (state.borrow_and_update().replacing, calls.borrow_and_update().waiting.is_empty());
            if replacing && quiet {
                return;
            }
            let woke = tokio::select! {
                woke = state.changed() => woke,
                woke = calls.changed() => woke,
            };
            if let Err(watch::error::RecvError { .. }) = woke {
                return future::pending().await;
            }
        }
    }

    async fn probe(&self, peer: &Peer<RoleClient>, initialized: bool) {
        let Some(Liveness { quiet, grace }) = self.inner.policy.liveness else { return future::pending().await };
        let mut calls = self.inner.calls.subscribe();
        loop {
            let Ok(heard) = calls.wait_for(|held| !held.waiting.is_empty()).await.map(|held| held.heard) else { return future::pending().await };
            if matches!(time::timeout_at(heard.checked_add(quiet).unwrap_or(heard), calls.changed()).await, Ok(Ok(()))) {
                continue;
            }
            let (waiting, latest) = {
                let held = calls.borrow();
                (BTreeSet::from_iter(held.waiting.values().map(|caller| caller.key.clone())), held.heard)
            };
            if waiting.is_empty() || latest > heard {
                continue;
            }
            let asked = if initialized { ClientRequest::PingRequest(PingRequest::default()) } else { ClientRequest::DiscoverRequest(DiscoverRequest::new(DiscoverRequestParams {})) };
            match time::timeout(grace, peer.send_request(asked)).await {
                Ok(Ok(_)) => {
                    self.inner.responsive.with_mut(|responsive| responsive.extend(waiting));
                    self.inner.hear();
                }
                Ok(Err(_)) | Err(time::error::Elapsed { .. }) if self.inner.responsive.with_mut(|responsive| waiting.is_subset(responsive)) => return,
                Ok(Err(_)) | Err(time::error::Elapsed { .. }) => {}
            }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod forward;
mod upstream;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use forward::Forward;
