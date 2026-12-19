use core::error::Error;
use core::fmt;
use core::future::ready;
use core::net::SocketAddr;
use core::pin::pin;
use core::time::Duration;
use std::collections::{BTreeSet, VecDeque};
use std::error::Report;
use std::sync::nonpoison::Mutex;
use std::sync::{Arc, OnceLock};

use futures::future::{OptionFuture, join, maybe_done};
use futures::stream::FuturesUnordered;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::errors::{Next, Remedy, fail, refuse};
use rasm_mcp::{Connection, Hub, resync};
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, ClientRequest, ClientResult, ErrorCode, GetMeta as _, GetPromptRequest, GetPromptRequestParams, InputRequest, InputRequiredResult, InputResponses,
    NotificationMetaObject, ProtocolVersion, ReadResourceRequest, ReadResourceRequestParams, ServerNotification, ServerPeerInfo, ServerRequest, SubscribeRequestParams, SubscriptionFilter,
};
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, PeerRequestOptions, RequestHandle, ServiceRole, Subscription, SubscriptionEnd, serve_client_with_lifecycle_and_ct};
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::transport::{DynamicTransportError, StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{ErrorData, Peer, RoleClient, RoleServer, ServiceError};
use serde::{Serialize, Serializer};
use tokio::sync::{Notify, broadcast, mpsc, oneshot, watch};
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

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Serialize)]
pub(crate) struct Status {
    phase: Phase,
    protocol: Option<ProtocolVersion>,
    starts: u32,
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
    Idle { cause: Option<Arc<NEVec<Cause>>> },
    Starting,
    Up { uplink: Arc<Uplink>, linger: Option<Duration> },
    Down { cause: Arc<NEVec<Cause>> },
    Stopped,
}

#[derive(Debug)]
enum Termination {
    Retired,
    Failed(Arc<NEVec<Cause>>),
    Stopped,
}

#[derive(Debug)]
struct Caller {
    callbacks: Option<mpsc::Sender<Callback>>,
    key: (String, Option<String>),
}

#[derive(Debug)]
struct Callback {
    request: ServerRequest,
    response: oneshot::Sender<Result<ClientResult, ErrorData>>,
}

impl Callback {
    async fn reply(mut self, peer: &Peer<RoleServer>, finished: &CancellationToken) {
        let replied = ask(peer, self.request, async {
            tokio::select! {
                () = finished.cancelled() => {}
                () = self.response.closed() => {}
            }
        })
        .await;
        let _sent = self.response.send(replied.map_err(refuse));
    }
}

impl Caller {
    async fn resume(peer: &Peer<RoleServer>, request: &mut ClientRequest, required: InputRequiredResult, pause: Duration, cancelled: &CancellationToken) -> Result<(), ErrorData> {
        let (input_responses, request_state) = match request {
            ClientRequest::CallToolRequest(CallToolRequest { params: CallToolRequestParams { input_responses, request_state, .. }, .. })
            | ClientRequest::GetPromptRequest(GetPromptRequest { params: GetPromptRequestParams { input_responses, request_state, .. }, .. })
            | ClientRequest::ReadResourceRequest(ReadResourceRequest { params: ReadResourceRequestParams { input_responses, request_state, .. }, .. }) => Ok((input_responses, request_state)),
            _ => Err(refuse(ServiceError::UnexpectedResponse)),
        }?;
        let round = cancelled.child_token();
        let answers = required.input_requests.into_iter().flatten().map(async |(name, input)| {
            let asked = match input {
                InputRequest::CreateMessage(message) => Ok(ServerRequest::CreateMessageRequest(message)),
                InputRequest::Elicitation(elicitation) => Ok(ServerRequest::ElicitRequest(elicitation)),
                InputRequest::ListRoots(roots) => Ok(ServerRequest::ListRootsRequest(roots)),
                _ => Err(refuse(ServiceError::UnexpectedResponse)),
            }?;
            let answered = ask(peer, asked, round.cancelled()).await.map_err(refuse)?;
            serde_json::to_value(answered).map(|answered| (name, answered)).map_err(fail)
        });
        let responses = answers
            .collect::<FuturesUnordered<_>>()
            .inspect(|answer| {
                answer.is_err().then(|| round.cancel());
            })
            .collect::<Vec<_>>()
            .await
            .into_iter()
            .collect::<Result<InputResponses, _>>()?;
        *input_responses = match responses {
            responses if responses.is_empty() => cancelled.run_until_cancelled(time::sleep(pause)).await.map(|()| None).ok_or_else(|| refuse(ServiceError::Cancelled { reason: None }))?,
            responses => Some(responses),
        };
        *request_state = required.request_state;
        Ok(())
    }
}

#[derive(Debug)]
struct Uplink {
    peer: Peer<RoleClient>,
    info: Arc<ServerPeerInfo>,
    stopping: CancellationToken,
    ended: watch::Receiver<Option<Termination>>,
    failure: OnceLock<Arc<DynamicTransportError>>,
    progress: ProgressDispatcher,
}

impl Uplink {
    fn failure(&self) -> Option<Cause> { self.failure.get().cloned().map(|reason| Cause::Transport { reason }) }

    #[expect(deprecated, reason = "servers opened with initialize take resources/subscribe, which rmcp deprecates for subscriptions/listen")]
    async fn follow(self: Arc<Self>, notifier: broadcast::Sender<ServerNotification>, filter: SubscriptionFilter) -> Result<(), ServiceError> {
        let fan = |mut notification: ServerNotification| {
            *notification.get_meta_mut() = NotificationMetaObject::default();
            let (Ok(_) | Err(broadcast::error::SendError(_))) = notifier.send(notification);
        };
        let peer = &self.peer;
        let filter = filter.supported_by(&self.info.capabilities);
        let next = async |mut subscribed: Subscription| {
            let received = subscribed.next().await?;
            match received {
                Some(notification) => {
                    fan(notification);
                    Ok(Some(((), subscribed)))
                }
                None if matches!(subscribed.end(), Some(SubscriptionEnd::Lagged { .. })) => {
                    let renewed = peer.listen(subscribed.acknowledged().clone()).await?;
                    let acknowledged = renewed.acknowledged();
                    resync(acknowledged, acknowledged.resource_subscriptions.iter().flatten().cloned()).for_each(fan);
                    Ok(Some(((), renewed)))
                }
                None => {
                    tracing::debug!(end = ?subscribed.end(), "server subscription ended");
                    Ok(None)
                }
            }
        };
        resync(&filter, []).for_each(fan);
        match filter {
            SubscriptionFilter { resource_subscriptions: uris, .. } if self.info.protocol_version.has_initialize() =>
                stream::iter(uris.into_iter().flatten()).then(|uri| peer.subscribe(SubscribeRequestParams::new(uri))).try_collect().await,
            filter if filter == SubscriptionFilter::default() => Ok(()),
            filter => stream::try_unfold(peer.listen(filter).await?, next).try_collect().await,
        }
    }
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
    fn serving(&self) -> Option<&Arc<Uplink>> {
        match &self.server {
            Server::Up { uplink, .. } if !uplink.stopping.is_cancelled() && !uplink.peer.is_transport_closed() => Some(uplink),
            Server::Idle { .. } | Server::Starting | Server::Up { .. } | Server::Down { .. } | Server::Stopped => None,
        }
    }

    fn due(&self) -> Option<Instant> {
        match (&self.server, self.calls.as_slice()) {
            (Server::Up { linger, .. }, []) => self.touched.checked_add(linger.unwrap_or_default()),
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
    #[error("transport failed: {}", Report::new(reason))]
    Transport {
        #[serde(serialize_with = "reported")]
        reason: Arc<DynamicTransportError>,
    },
    #[error(transparent)]
    Exited(Exit),
}

#[derive(Debug, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
enum ProxyError<'cause> {
    #[error("server connection lost")]
    Lost,
    #[error("{method} unrouted: {reason}")]
    Unrouted { method: String, reason: RouteRefusal },
    #[error("{outage}: {}", cause.iter().format(", "))]
    #[serde(untagged)]
    Unavailable {
        #[serde(rename = "_tag")]
        outage: Outage,
        cause: &'cause NEVec<Cause>,
    },
}

#[derive(Debug, Serialize, derive_more::Display)]
enum Outage {
    #[display("server down")]
    Down,
    #[display("server down after queuing the call")]
    Dropped,
}

impl Remedy for ProxyError<'_> {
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
    timeouts: Timeouts,
    pub(crate) http: StreamableHttpService<Connection<Relay>, LocalSessionManager>,
    pub(crate) stopping: CancellationToken,
}

impl Proxy {
    // --- [LIFECYCLE]

    pub(crate) async fn new(command: Command, timeouts: Timeouts, bound: SocketAddr, stopping: CancellationToken) -> Arc<Self> {
        let now = Instant::now();
        let state = State { touched: now, heard: now, .. };
        let build = async |notifier| Ok::<_, !>(Relay { command, launch: Mutex::default(), state: watch::Sender::new(state), demand: Notify::new(), notifier });
        let hub = Hub::new(build).await.into_ok();
        let http = hub.http(bound, Arc::default(), StreamableHttpServerConfig::default());
        Arc::new(Self { hub, timeouts, http, stopping })
    }

    pub(crate) fn pid(&self) -> Option<u32> { self.hub.service().launch.lock().pid }

    pub(crate) fn retire_unstarted(&self) -> bool {
        self.hub.service().state.send_if_modified(|held| (held.starts == 0 && matches!(held.server, Server::Idle { .. })).then(|| held.server = Server::Stopped).is_some())
    }

    #[must_use]
    pub(crate) fn status(&self) -> Status {
        let relay = self.hub.service();
        let held = relay.state.borrow();
        let cause = match &held.server {
            Server::Idle { cause } => cause.as_deref(),
            Server::Down { cause } => Some(cause.as_ref()),
            Server::Starting | Server::Up { .. } | Server::Stopped => None,
        };
        Status {
            phase: Phase::from(&held.server),
            protocol: held.last.as_ref().map(|(info, _)| info.protocol_version.clone()),
            starts: held.starts,
            failures: held.failures,
            cause: cause.cloned(),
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
                .ok()
                .filter(|found| *found != launched)
                .map(|_| observed)
        }))
        .await;
        let replaced = changed.flatten().is_some_and(|observed| {
            relay.state.send_if_modified(|held| match &mut held.server {
                Server::Up { uplink, linger } if Arc::ptr_eq(uplink, &observed) => linger.take().is_some(),
                Server::Idle { .. } | Server::Starting | Server::Up { .. } | Server::Down { .. } | Server::Stopped => false,
            })
        });
        replaced.then(|| tracing::info!(program = %relay.command.program.display(), "server program resolves to another file, server replaced"));
    }

    pub(crate) async fn run(self: Arc<Self>) {
        async fn serve(proxy: &Proxy, ended: watch::Receiver<Option<Termination>>) -> Result<(), NEVec<Cause>> {
            const TAIL: usize = 8;
            const LINE: u64 = 4 << 10;
            let relay = proxy.hub.service();
            let (started, stop) = (Instant::now(), proxy.stopping.child_token());
            relay.state.send_modify(|held| {
                held.server = Server::Starting;
                held.starts = held.starts.saturating_add(1);
            });
            match stop.run_until_cancelled(relay.command.spawn(&relay.launch)).await {
                None => Ok(()),
                Some(spawned) => {
                    let (mut child, reader, writer) = spawned.map_err(|error| NEVec::new(Cause::Exited(Exit { status: Report::new(&error).to_string().into(), stderr: Vec::new() })))?;
                    let (mut tail, stderr) = (VecDeque::new(), child.stderr().take());
                    let lifecycle = ClientLifecycleMode::Auto {
                        preferred_versions: Vec::from_iter(ProtocolVersion::KNOWN_VERSIONS.iter().rev().cloned()),
                        legacy_version: Some(ProtocolVersion::LATEST_WITH_INITIALIZE),
                    };
                    let progress = ProgressDispatcher::new();
                    let connecting =
                        serve_client_with_lifecycle_and_ct(Upstream { hub: proxy.hub.clone(), stopping: stop.clone(), progress: progress.clone() }, (reader, writer), lifecycle, stop.clone());
                    let mut session = pin!(maybe_done(async {
                        let _ended = stop.drop_guard_ref();
                        let opened = match time::timeout(proxy.timeouts.startup_timeout, connecting).await {
                            Ok(Ok(running)) => running.peer_info().zip(Some(running)).ok_or(Either::Right(ClientInitializeError::ExpectedInitResult(None))),
                            Ok(Err(refused)) => Err(Either::Right(refused)),
                            Err(elapsed) => Err(Either::Left(elapsed)),
                        };
                        let (info, running) = opened.map_err(|reason| Some(Cause::Handshake { reason: Arc::new(reason) }))?;
                        let (peer, cost) = (running.peer().clone(), started.elapsed());
                        tracing::debug!(protocol = %info.protocol_version, ?cost, "server linked");
                        let uplink = Arc::new(Uplink { peer: peer.clone(), info, stopping: stop.clone(), ended, failure: OnceLock::new(), progress });
                        relay.state.send_modify(|held| {
                            held.last = Some((uplink.info.clone(), cost));
                            held.server = Server::Up { uplink: uplink.clone(), linger: Some(proxy.timeouts.linger(cost)) };
                            held.touched = Instant::now();
                            held.heard = held.touched;
                        });
                        tokio::select! {
                            biased;
                            quit = running.waiting() => {
                                tracing::debug!(?quit, "server link ended");
                                Err(uplink.failure())
                            }
                            () = stop.cancelled() => Err(uplink.failure()),
                            true = relay.retired() => Ok(()),
                            true = relay.halted(&peer) => Err(Some(Cause::Unresponsive)),
                        }
                    }));
                    let lines = stderr.map(|stderr| {
                        rasm_cli::process::lines(stderr, LINE, |line| {
                            tracing::debug!(line, "server stderr");
                            tail.retain_back(TAIL - 1);
                            tail.push_back(Box::from(line));
                        })
                    });
                    let attached = join(session.as_mut(), OptionFuture::from(lines));
                    let reaped = child.reap(GRACE, stop.cancelled().map(|()| GRACE), attached).await;
                    stop.cancel();
                    relay.launch.with_mut(|held| held.pid = None);
                    relay.state.send_modify(|held| held.calls.clear());
                    let (reaped, status) = reaped.map_or_else(|error| (false, Report::new(error).to_string()), |(status, _)| (true, status.to_string()));
                    let exit = Exit { status: status.into(), stderr: tail.into() };
                    tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&exit), "server stopped");
                    match session.as_mut().take_output() {
                        Some(Ok(())) if reaped => Ok(()),
                        Some(Err(Some(fault))) => Err(NEVec::from((fault, vec![Cause::Exited(exit)]))),
                        Some(Ok(()) | Err(None)) | None => Err(NEVec::new(Cause::Exited(exit))),
                    }
                }
            }
        }

        let _sessions = self.http.config.cancellation_token.drop_guard_ref();
        let serving = stream::unfold(self.clone(), async |proxy| {
            proxy.stopping.run_until_cancelled(proxy.hub.service().demand.notified()).await?;
            let relay = proxy.hub.service();
            let (ended, waiting) = watch::channel(None);
            let termination = match (Box::pin(serve(&proxy, waiting)).await, proxy.stopping.is_cancelled()) {
                (_, true) => Termination::Stopped,
                (Ok(()), false) => Termination::Retired,
                (Err(cause), false) => Termination::Failed(Arc::new(cause)),
            };
            let backoff = match &termination {
                Termination::Failed(cause) => Some(cause.clone()),
                Termination::Retired | Termination::Stopped => None,
            };
            drop(ended.send_replace(Some(termination)));
            proxy.stopping.run_until_cancelled(OptionFuture::from(backoff.map(|cause| relay.backoff(cause)))).await;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn answer<R>(mut request: RequestHandle<R>, cancelled: impl Future<Output = ()>) -> Result<R::PeerResp, ServiceError>
where R: ServiceRole {
    tokio::select! {
        biased;
        received = &mut request.rx => received.map_err(|oneshot::error::RecvError { .. }| ServiceError::TransportClosed)?,
        () = cancelled => {
            request.options.timeout = Some(Duration::ZERO);
            request.await_response().await.map_err(|error| match error {
                ServiceError::Timeout { .. } => ServiceError::Cancelled { reason: None },
                other => other,
            })
        },
    }
}

async fn ask<R>(peer: &Peer<R>, request: R::Req, cancelled: impl Future<Output = ()>) -> Result<R::PeerResp, ServiceError>
where R: ServiceRole {
    let mut cancelled = pin!(cancelled);
    let opened = tokio::select! {
        biased;
        () = &mut cancelled => Err(ServiceError::Cancelled { reason: None }),
        opened = peer.send_cancellable_request(request, PeerRequestOptions::default()) => opened,
    }?;
    answer(opened, cancelled).await
}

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
