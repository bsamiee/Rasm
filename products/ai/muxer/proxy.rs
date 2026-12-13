use core::error::Error;
use core::future::ready;
use core::net::SocketAddr;
use core::num::NonZero;
use core::ops::ControlFlow;
use core::pin::pin;
use core::time::Duration;
use core::{fmt, iter};
use std::collections::{BTreeSet, VecDeque};
use std::error::Report;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use backon::{BackoffBuilder as _, ExponentialBuilder};
use futures::future::{OptionFuture, join3, maybe_done};
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::{Connection, Hub, Next, Remedy, resync};
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{ErrorCode, GetMeta as _, NotificationMetaObject, PingRequest, ProtocolVersion, ServerNotification, ServerPeerInfo, SubscribeRequestParams, SubscriptionFilter};
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, PeerRequestOptions, Subscription, SubscriptionEnd, serve_client_with_lifecycle_and_ct};
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{Peer, RoleClient, RoleServer, ServiceError};
use serde::{Serialize, Serializer};
use tokio::sync::{Notify, broadcast, watch};
use tokio::time::{self, Instant};
use tokio_util::sync::CancellationToken;

use self::relay::Relay;
use self::upstream::Upstream;
use crate::command::{Command, GRACE, Launch, LaunchError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Serialize, derive_more::Display, derive_more::Error)]
#[display(rename_all = "kebab-case")]
#[serde(rename_all = "kebab-case")]
enum RouteRefusal {
    Idle,
    CallerAmbiguous,
    InputRequired,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(crate) struct IdleTimeout {
    pub(crate) ratio: u32,
    pub(crate) floor: Duration,
    pub(crate) ceiling: Duration,
}

#[derive(Debug, Serialize)]
pub(crate) struct Status {
    #[serde(flatten)]
    command: Command,
    phase: Phase,
    protocol: Option<ProtocolVersion>,
    pub(crate) starts: u32,
    failures: usize,
    cause: Option<NEVec<Cause>>,
    cost: Option<Duration>,
    calls: usize,
    #[serde(flatten)]
    pub(crate) launch: Launch,
}

#[derive(Debug, strum::EnumDiscriminants)]
#[strum_discriminants(name(Phase), derive(Serialize), serde(rename_all = "lowercase"))]
enum Server {
    Idle { cause: Option<NEVec<Cause>> },
    Starting,
    Up { linger: Option<Duration> },
    Down { cause: NEVec<Cause> },
    Stopped,
}

#[derive(Debug)]
struct Caller {
    peer: Peer<RoleServer>,
    initialized: bool,
    key: (String, Option<String>),
}

#[derive(Debug, Clone)]
struct Uplink {
    peer: Peer<RoleClient>,
    info: Arc<ServerPeerInfo>,
    cost: Duration,
    start: u32,
}

impl Uplink {
    #[expect(deprecated, reason = "servers opened with initialize take resources/subscribe, which rmcp deprecates for subscriptions/listen")]
    async fn follow(&self, notifier: &broadcast::Sender<ServerNotification>, filter: &SubscriptionFilter) -> Result<(), ServiceError> {
        let fan = |mut notification: ServerNotification| {
            *notification.get_meta_mut() = NotificationMetaObject::default();
            let (Ok(_) | Err(broadcast::error::SendError(_))) = notifier.send(notification);
        };
        let step = async |mut subscription: Subscription| {
            let received = subscription.next().await?;
            match (received, subscription.end()) {
                (Some(notification), _) => Ok(Some((Either::Left(iter::once(notification)), subscription))),
                (None, Some(SubscriptionEnd::Lagged { .. })) => {
                    let renewed = self.peer.listen(subscription.acknowledged().clone()).await?;
                    let acknowledged = renewed.acknowledged();
                    let missed = resync(acknowledged, acknowledged.resource_subscriptions.clone().into_iter().flatten());
                    Ok(Some((Either::Right(missed), renewed)))
                }
                (None, end) => {
                    tracing::debug!(?end, "server subscription ended");
                    Ok::<_, ServiceError>(None)
                }
            }
        };
        let filter = filter.supported_by(&self.info.capabilities);
        resync(&filter, []).for_each(fan);
        match filter {
            SubscriptionFilter { resource_subscriptions: uris, .. } if self.info.protocol_version.has_initialize() =>
                stream::iter(uris.into_iter().flatten()).then(async |uri| self.peer.subscribe(SubscribeRequestParams::new(uri)).await).try_collect().await,
            filter if filter == SubscriptionFilter::default() => Ok(()),
            filter => stream::try_unfold(self.peer.listen(filter).await?, step).map_ok(|notifications| notifications.for_each(fan)).try_collect().await,
        }
    }
}

#[derive(Debug)]
struct State {
    server: Server = Server::Idle { cause: None },
    uplink: Option<Uplink> = None,
    starts: u32 = 0,
    failures: usize = 0,
    calls: Vec<Arc<Caller>> = Vec::new(),
    responsive: BTreeSet<(String, Option<String>)> = BTreeSet::new(),
    touched: Instant,
    heard: Instant,
}

impl State {
    fn serving(&self) -> Option<&Uplink> { self.uplink.as_ref().filter(|_| matches!(self.server, Server::Up { .. })) }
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
struct Exit {
    status: Box<str>,
    stderr: Vec<Box<str>>,
}

#[derive(Debug, Clone, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
enum Cause {
    #[error("handshake refused: {}", Report::new(reason))]
    Handshake {
        #[serde(serialize_with = "reported")]
        reason: Arc<Either<time::error::Elapsed, ClientInitializeError>>,
    },
    #[error("unresponsive")]
    Unresponsive,
    #[error(transparent)]
    Exited(Exit),
}

impl From<Cause> for NEVec<Cause> {
    fn from(value: Cause) -> Self { Self::new(value) }
}

#[derive(Debug, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
enum ProxyError {
    #[error("server connection lost")]
    Lost,
    #[error("{method} unrouted: {reason}")]
    Unrouted { method: String, reason: RouteRefusal },
    #[error("{outage}: {}", cause.iter().format(", "))]
    #[serde(untagged)]
    Unavailable {
        #[serde(rename = "_tag")]
        outage: Outage,
        cause: NEVec<Cause>,
    },
}

#[derive(Debug, Serialize, derive_more::Display)]
enum Outage {
    #[display("server down")]
    Down,
    #[display("server down, call sent")]
    Dropped,
}

impl Remedy for ProxyError {
    fn next(&self) -> Option<Next> {
        match self {
            Self::Unavailable { .. } | Self::Lost | Self::Unrouted { reason: RouteRefusal::CallerAmbiguous, .. } => Some(Next::Retry),
            Self::Unrouted { reason: RouteRefusal::Idle | RouteRefusal::InputRequired, .. } => None,
        }
    }

    fn code(&self) -> ErrorCode {
        match self {
            Self::Unrouted { .. } => ErrorCode::METHOD_NOT_FOUND,
            Self::Unavailable { .. } | Self::Lost => ErrorCode::INTERNAL_ERROR,
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Proxy {
    hub: Arc<Hub<Relay>>,
    pub(crate) http: StreamableHttpService<Connection<Relay>, LocalSessionManager>,
    pub(crate) stopping: CancellationToken,
}

impl Proxy {
    // --- [LIFECYCLE]

    pub(crate) async fn new(command: Command, idle: IdleTimeout, bound: SocketAddr, stopping: CancellationToken) -> Arc<Self> {
        let now = Instant::now();
        let state = State { touched: now, heard: now, .. };
        let build =
            async |notifier| Ok::<_, !>(Relay { command, idle, launch: Mutex::default(), state: watch::Sender::new(state), demand: Notify::new(), progress: ProgressDispatcher::new(), notifier });
        let hub = Hub::new(build).await.into_ok();
        let http = hub.http(bound, Arc::default(), StreamableHttpServerConfig::default());
        Arc::new(Self { hub, http, stopping })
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
            command: relay.command.clone(),
            phase: Phase::from(&held.server),
            protocol: held.uplink.as_ref().map(|uplink| uplink.info.protocol_version.clone()),
            starts: held.starts,
            failures: held.failures,
            cause,
            cost: held.uplink.as_ref().map(|uplink| uplink.cost),
            calls: held.calls.len(),
            launch: relay.launch.get_cloned(),
        }
    }

    pub(crate) async fn refresh(&self) {
        let relay = self.hub.service();
        let Launch { binary, search, .. } = relay.launch.get_cloned();
        OptionFuture::from(binary.map(async |launched| match relay.command.locate(search).await {
            Ok(found) => {
                let replaced = found != launched
                    && relay.state.send_if_modified(|held| match &mut held.server {
                        Server::Up { linger } => linger.take().is_some(),
                        Server::Idle { .. } | Server::Starting | Server::Down { .. } | Server::Stopped => false,
                    });
                replaced.then(|| tracing::info!(program = %relay.command.program.display(), "server program resolves to another file, server replaced"));
            }
            Err(error) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), program = %relay.command.program.display(), "server program unread"),
        }))
        .await;
    }

    pub(crate) async fn run(self: Arc<Self>) {
        const RESTART: ExponentialBuilder = ExponentialBuilder::new().with_min_delay(Duration::from_secs(1)).with_max_delay(Duration::from_mins(5)).without_max_times();
        const BUFFER: NonZero<usize> = NonZero::new(256 << 10).unwrap();
        const TAIL: usize = 8;
        const LINE: u64 = 4 << 10;
        const HANDSHAKE: Duration = Duration::from_secs(30);
        const QUIET: Duration = Duration::from_mins(2);
        const PING: Duration = Duration::from_mins(1);
        let relay = self.hub.service();
        let serve = async || {
            let (started, stop) = (Instant::now(), self.stopping.child_token());
            relay.state.send_modify(|held| {
                held.server = Server::Starting;
                held.starts = held.starts.saturating_add(1);
            });
            match stop.run_until_cancelled(relay.command.prepare(&relay.launch)).await {
                None => Ok(()),
                Some(prepared) => {
                    let spawned = try bikeshed Result<_, LaunchError> { rasm_process::spawn(prepared?, BUFFER, GRACE)? };
                    let (mut child, reader, writer) = spawned.map_err(|error| Cause::Exited(Exit { status: Report::new(&error).to_string().into(), stderr: Vec::new() }))?;
                    relay.launch.with_mut(|held| held.pid = child.id());
                    let (mut tail, stderr) = (VecDeque::new(), child.stderr().take());
                    let mut session = pin!(maybe_done(async {
                        let _ended = stop.drop_guard_ref();
                        let lifecycle = ClientLifecycleMode::Auto {
                            preferred_versions: Vec::from_iter(ProtocolVersion::KNOWN_VERSIONS.iter().rev().cloned()),
                            legacy_version: Some(ProtocolVersion::LATEST_WITH_INITIALIZE),
                        };
                        let opened = try bikeshed Result<_, Either<time::error::Elapsed, ClientInitializeError>> {
                            let connecting = serve_client_with_lifecycle_and_ct(Upstream(Arc::clone(&self.hub)), (reader, writer), lifecycle, stop.clone());
                            let running = time::timeout(HANDSHAKE, connecting).await.map_err(Either::Left)?.map_err(Either::Right)?;
                            let info = running.peer_info().ok_or(Either::Right(ClientInitializeError::ExpectedInitResult(None)))?;
                            (running, info)
                        };
                        let (running, info) = opened.map_err(|reason| Cause::Handshake { reason: Arc::new(reason) })?;
                        let (peer, cost) = (running.peer().clone(), started.elapsed());
                        let IdleTimeout { ratio, floor, ceiling } = relay.idle;
                        tracing::debug!(protocol = %info.protocol_version, ?cost, "server linked");
                        relay.state.send_modify(|held| {
                            held.server = Server::Up { linger: Some(cost.saturating_mul(ratio).clamp(floor, ceiling)) };
                            held.uplink = Some(Uplink { peer: peer.clone(), info, cost, start: held.starts });
                            held.touched = Instant::now();
                            held.heard = held.touched;
                        });
                        let due = |held: &State| match (&held.server, &held.calls) {
                            (Server::Up { linger }, []) => held.touched.checked_add(linger.unwrap_or_default()),
                            (Server::Idle { .. } | Server::Starting | Server::Up { .. } | Server::Down { .. } | Server::Stopped, _) => None,
                        };
                        let retired = |held: &mut State| match due(held) {
                            Some(at) if at <= Instant::now() => {
                                held.server = Server::Idle { cause: None };
                                true
                            }
                            Some(_) | None => false,
                        };
                        let retiring = stream::unfold(relay.state.subscribe(), async |mut state| {
                            OptionFuture::from((!relay.state.send_if_modified(retired)).then_some(async move {
                                let at = due(&state.borrow_and_update());
                                let woken = tokio::select! {
                                    Some(()) = OptionFuture::from(at.map(time::sleep_until)) => Ok(()),
                                    changed = state.changed() => changed,
                                };
                                (woken, state)
                            }))
                            .await
                        });
                        let probing = stream::unfold(relay.state.subscribe(), async |mut state| {
                            let round = try bikeshed Result<ControlFlow<()>, watch::error::RecvError> {
                                let (silence, waiting) =
                                    state.wait_for(|held| !held.calls.is_empty()).await.map(|held| (held.heard.elapsed(), BTreeSet::from_iter(held.calls.iter().map(|caller| caller.key.clone()))))?;
                                let pinged = async { peer.send_request_with_option(PingRequest::default().into(), PeerRequestOptions::with_timeout(PING)).await?.await_response().await };
                                match time::timeout(QUIET.saturating_sub(silence), state.changed()).await {
                                    Ok(changed) => changed.map(ControlFlow::Continue)?,
                                    Err(time::error::Elapsed { .. }) => match pinged.await {
                                        Ok(_) | Err(ServiceError::McpError(_)) => {
                                            relay.state.send_modify(|held| {
                                                held.responsive.extend(waiting);
                                                held.heard = Instant::now();
                                            });
                                            ControlFlow::Continue(())
                                        }
                                        Err(unanswered) if waiting.is_subset(&relay.state.borrow().responsive) => {
                                            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&unanswered), "server probe unanswered, server halted");
                                            ControlFlow::Break(())
                                        }
                                        Err(unanswered) => {
                                            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&unanswered), "server probe unanswered");
                                            ControlFlow::Continue(())
                                        }
                                    },
                                }
                            };
                            Some((round, state))
                        });
                        let mut halted = pin!(probing.try_filter_map(|flow| ready(Ok(flow.break_value()))));
                        tokio::select! {
                            biased;
                            quit = running.waiting() => {
                                tracing::debug!(?quit, "server link ended");
                                Err(None)
                            }
                            Ok(()) = retiring.try_for_each(|()| ready(Ok(()))) => Ok(()),
                            Ok(Some(())) = halted.try_next() => Err(Some(Cause::Unresponsive)),
                        }
                    }));
                    let lines = stderr.map(|stderr| {
                        rasm_process::lines(stderr, LINE, |line| {
                            tracing::debug!(line, "server stderr");
                            tail.retain_back(TAIL - 1);
                            tail.push_back(Box::from(line));
                        })
                    });
                    let lists = SubscriptionFilter::builder().tools_list_changed().prompts_list_changed().resources_list_changed().build();
                    let attached = Box::pin(join3(session.as_mut(), OptionFuture::from(lines), stop.run_until_cancelled(relay.follow(lists))));
                    let reaped = rasm_process::reap(child, GRACE, stop.cancelled().map(|()| GRACE), attached).await;
                    relay.launch.with_mut(|held| held.pid = None);
                    let status = reaped.map_or_else(|error| Report::new(&error).to_string(), |(status, _)| status.to_string());
                    let exit = Exit { status: status.into(), stderr: tail.into() };
                    tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&exit), "server stopped");
                    match session.as_mut().take_output() {
                        Some(Ok(())) => Ok(()),
                        Some(Err(Some(fault))) => Err(NEVec::from((fault, vec![Cause::Exited(exit)]))),
                        Some(Err(None)) | None => Err(Cause::Exited(exit).into()),
                    }
                }
            }
        };
        stream::unfold((), async |()| self.stopping.run_until_cancelled(relay.demand.notified()).await.map(|()| ((), ())))
            .for_each(async |()| {
                let failed = serve().await.err().filter(|_| !self.stopping.is_cancelled());
                let backoff = failed.map(|cause| {
                    let failures = relay.state.borrow().failures;
                    let delay = RESTART.build().nth(failures).unwrap_or_default();
                    tracing::debug!({ EXCEPTION_MESSAGE } = %cause.iter().format(", "), failures, ?delay, "server down");
                    relay.state.send_modify(|held| {
                        held.server = Server::Down { cause: cause.clone() };
                        held.failures = failures.saturating_add(1);
                    });
                    time::sleep(delay).map(|()| relay.state.send_modify(|held| held.server = Server::Idle { cause: Some(cause) }))
                });
                self.stopping.run_until_cancelled(OptionFuture::from(backoff)).await;
            })
            .await;
        relay.state.send_modify(|held| held.server = Server::Stopped);
        self.hub.drain().await;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn reported<E, S>(error: &E, serializer: S) -> Result<S::Ok, S::Error>
where
    E: Error,
    S: Serializer,
{
    serializer.collect_str(&Report::new(error))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod relay;
mod upstream;
