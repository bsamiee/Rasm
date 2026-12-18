use core::error::Error;
use core::net::SocketAddr;
use core::pin::pin;
use core::time::Duration;
use core::{fmt, iter};
use std::collections::{BTreeSet, VecDeque};
use std::error::Report;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use futures::future::{OptionFuture, join3, maybe_done};
use futures::stream::FuturesUnordered;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::{Connection, Hub, Next, Remedy, fail, refuse, resync};
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, ClientRequest, ErrorCode, GetMeta as _, GetPromptRequest, GetPromptRequestParams, InputRequest, InputRequiredResult, InputResponses,
    NotificationMetaObject, ProtocolVersion, ReadResourceRequest, ReadResourceRequestParams, ServerNotification, ServerPeerInfo, ServerRequest, SubscribeRequestParams, SubscriptionFilter,
};
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, Subscription, SubscriptionEnd, serve_client_with_lifecycle_and_ct};
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{ErrorData, Peer, RoleClient, RoleServer, ServiceError};
use serde::{Serialize, Serializer};
use tokio::sync::{Notify, broadcast, watch};
use tokio::time::{self, Instant};
use tokio_util::sync::CancellationToken;

use self::relay::Relay;
use self::upstream::Upstream;
use crate::Timeouts;
use crate::command::{Command, GRACE, Launch};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Serialize, derive_more::Display, derive_more::Error)]
#[display(rename_all = "kebab-case")]
#[serde(rename_all = "kebab-case")]
enum RouteRefusal {
    Idle,
    CallerAmbiguous,
    InputRequired,
}

#[derive(Debug, Serialize, derive_more::Display, derive_more::Error)]
#[display(rename_all = "kebab-case")]
#[serde(rename_all = "kebab-case")]
enum RootRefusal {
    Unaddressed,
    Unoffered,
    Unusable,
}

// --- [MODELS] --------------------------------------------------------------------------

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

impl Caller {
    async fn resume(&self, request: &mut ClientRequest, required: InputRequiredResult, pause: Duration) -> Result<(), ErrorData> {
        let (input_responses, request_state) = match request {
            ClientRequest::CallToolRequest(CallToolRequest { params: CallToolRequestParams { input_responses, request_state, .. }, .. })
            | ClientRequest::GetPromptRequest(GetPromptRequest { params: GetPromptRequestParams { input_responses, request_state, .. }, .. })
            | ClientRequest::ReadResourceRequest(ReadResourceRequest { params: ReadResourceRequestParams { input_responses, request_state, .. }, .. }) => Ok((input_responses, request_state)),
            _ => Err(refuse(ServiceError::UnexpectedResponse)),
        }?;
        let answers = required.input_requests.into_iter().flatten().map(async |(name, input)| {
            let asked = match input {
                InputRequest::CreateMessage(message) => Ok(ServerRequest::CreateMessageRequest(message)),
                InputRequest::Elicitation(elicitation) => Ok(ServerRequest::ElicitRequest(elicitation)),
                InputRequest::ListRoots(roots) => Ok(ServerRequest::ListRootsRequest(roots)),
                _ => Err(refuse(ServiceError::UnexpectedResponse)),
            }?;
            let answered = self.peer.send_request(asked).await.map_err(refuse)?;
            serde_json::to_value(answered).map(|answered| (name, answered)).map_err(fail)
        });
        *input_responses = match answers.collect::<FuturesUnordered<_>>().try_collect::<InputResponses>().await? {
            responses if responses.is_empty() => time::sleep(pause).map(|()| None).await,
            responses => Some(responses),
        };
        *request_state = required.request_state;
        Ok(())
    }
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
    async fn follow(self, notifier: broadcast::Sender<ServerNotification>, filter: SubscriptionFilter) -> Result<(), ServiceError> {
        let fan = |mut notification: ServerNotification| {
            *notification.get_meta_mut() = NotificationMetaObject::default();
            let (Ok(_) | Err(broadcast::error::SendError(_))) = notifier.send(notification);
        };
        let step = async |mut subscription: Subscription| {
            let received = subscription.next().await?;
            let lagged = (received.is_none() && matches!(subscription.end(), Some(SubscriptionEnd::Lagged { .. }))).then(|| subscription.acknowledged().clone());
            let renewed = OptionFuture::from(lagged.map(|acknowledged| self.peer.listen(acknowledged))).await.transpose()?;
            Ok::<_, ServiceError>(match (received, renewed) {
                (Some(notification), _) => Some((Either::Left(iter::once(notification)), subscription)),
                (None, Some(renewed)) => Some((Either::Right(resync(renewed.acknowledged(), renewed.acknowledged().resource_subscriptions.clone().into_iter().flatten())), renewed)),
                (None, None) => {
                    tracing::debug!(end = ?subscription.end(), "server subscription ended");
                    None
                }
            })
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

    fn started(&self) -> Option<u32> { self.serving().map(|uplink| uplink.start) }

    fn waiting(&self) -> (Duration, BTreeSet<(String, Option<String>)>) { (self.heard.elapsed(), self.calls.iter().map(|caller| caller.key.clone()).collect()) }

    fn due(&self) -> Option<Instant> {
        match (&self.server, self.calls.as_slice()) {
            (Server::Up { linger }, []) => self.touched.checked_add(linger.unwrap_or_default()),
            (Server::Idle { .. } | Server::Starting | Server::Up { .. } | Server::Down { .. } | Server::Stopped, _) => None,
        }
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
    #[error("session roots unresolved: {reason}")]
    Unrooted { reason: RootRefusal },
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
            Self::Unrouted { reason: RouteRefusal::Idle | RouteRefusal::InputRequired, .. } | Self::Unrooted { .. } => None,
        }
    }

    fn code(&self) -> ErrorCode {
        match self {
            Self::Unrouted { .. } => ErrorCode::METHOD_NOT_FOUND,
            Self::Unrooted { .. } => ErrorCode::INVALID_REQUEST,
            Self::Unavailable { .. } | Self::Lost => ErrorCode::INTERNAL_ERROR,
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Proxy {
    hub: Arc<Hub<Relay>>,
    timeouts: Timeouts,
    pub(crate) http: StreamableHttpService<Connection<Relay>, LocalSessionManager>,
    pub(crate) stopping: CancellationToken,
}

impl Proxy {
    // --- [LIFECYCLE]

    pub(crate) async fn new(command: Command, timeouts: Timeouts, bound: SocketAddr, stopping: CancellationToken) -> Arc<Self> {
        let now = Instant::now();
        let state = State { touched: now, heard: now, .. };
        let build =
            async |notifier| Ok::<_, !>(Relay { command, launch: Mutex::default(), state: watch::Sender::new(state), demand: Notify::new(), progress: ProgressDispatcher::new(), notifier });
        let hub = Hub::new(build).await.into_ok();
        let http = hub.http(bound, Arc::default(), StreamableHttpServerConfig::default());
        Arc::new(Self { hub, http, timeouts, stopping })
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
        let located = OptionFuture::from(binary.map(async |launched| relay.command.locate(search).await.map(|found| found != launched))).await.transpose();
        let replaced =
            located.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), program = %relay.command.endpoint.program.display(), "server program unread")).is_ok_and(|moved| {
                moved == Some(true)
                    && relay.state.send_if_modified(|held| match &mut held.server {
                        Server::Up { linger } => linger.take().is_some(),
                        Server::Idle { .. } | Server::Starting | Server::Down { .. } | Server::Stopped => false,
                    })
            });
        replaced.then(|| tracing::info!(program = %relay.command.endpoint.program.display(), "server program resolves to another file, server replaced"));
    }

    pub(crate) async fn run(self: Arc<Self>) {
        let relay = self.hub.service();
        let demands = stream::repeat(()).then(|()| relay.demand.notified()).take_until(self.stopping.cancelled());
        demands
            .for_each(async |()| {
                let failed = self.serve().await.err().filter(|_| !self.stopping.is_cancelled());
                self.stopping.run_until_cancelled(OptionFuture::from(failed.map(|cause| relay.backoff(cause)))).await;
            })
            .await;
        relay.state.send_modify(|held| held.server = Server::Stopped);
        self.hub.drain().await;
    }

    async fn serve(&self) -> Result<(), NEVec<Cause>> {
        const TAIL: usize = 8;
        const LINE: u64 = 4 << 10;
        let relay = self.hub.service();
        let (started, stop) = (Instant::now(), self.stopping.child_token());
        relay.state.send_modify(|held| {
            held.server = Server::Starting;
            held.starts = held.starts.saturating_add(1);
        });
        match stop.run_until_cancelled(relay.command.spawn(&relay.launch)).await {
            None => Ok(()),
            Some(spawned) => {
                let (mut child, reader, writer) = spawned.map_err(|error| Cause::Exited(Exit { status: Report::new(&error).to_string().into(), stderr: Vec::new() }))?;
                let (mut tail, stderr) = (VecDeque::new(), child.stderr().take());
                let lifecycle = ClientLifecycleMode::Auto {
                    preferred_versions: Vec::from_iter(ProtocolVersion::KNOWN_VERSIONS.iter().rev().cloned()),
                    legacy_version: Some(ProtocolVersion::LATEST_WITH_INITIALIZE),
                };
                let connecting = serve_client_with_lifecycle_and_ct(Upstream(self.hub.clone()), (reader, writer), lifecycle, stop.clone());
                let mut session = pin!(maybe_done(async {
                    let _ended = stop.drop_guard_ref();
                    let opened = match time::timeout(self.timeouts.startup_timeout, connecting).await {
                        Ok(Ok(running)) => running.peer_info().zip(Some(running)).ok_or(Either::Right(ClientInitializeError::ExpectedInitResult(None))),
                        Ok(Err(refused)) => Err(Either::Right(refused)),
                        Err(elapsed) => Err(Either::Left(elapsed)),
                    };
                    let (info, running) = opened.map_err(|reason| Some(Cause::Handshake { reason: Arc::new(reason) }))?;
                    let (peer, cost) = (running.peer().clone(), started.elapsed());
                    tracing::debug!(protocol = %info.protocol_version, ?cost, "server linked");
                    relay.state.send_modify(|held| {
                        held.server = Server::Up { linger: Some(self.timeouts.linger(cost)) };
                        held.uplink = Some(Uplink { peer: peer.clone(), info, cost, start: held.starts });
                        held.touched = Instant::now();
                        held.heard = held.touched;
                    });
                    tokio::select! {
                        biased;
                        quit = running.waiting() => {
                            tracing::debug!(?quit, "server link ended");
                            Err(None)
                        }
                        true = relay.retired() => Ok(()),
                        true = relay.halted(&peer) => Err(Some(Cause::Unresponsive)),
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
                let exit = Exit { status: reaped.map_or_else(|error| Report::new(&error).to_string(), |(status, _)| status.to_string()).into(), stderr: tail.into() };
                tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&exit), "server stopped");
                match session.as_mut().take_output() {
                    Some(Ok(())) => Ok(()),
                    Some(Err(Some(fault))) => Err(NEVec::from((fault, vec![Cause::Exited(exit)]))),
                    Some(Err(None)) | None => Err(Cause::Exited(exit).into()),
                }
            }
        }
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
pub(crate) mod session;
mod upstream;
