use core::future::ready;
use core::mem::DropGuard;
use core::ops::Range;
use core::pin::pin;
use core::time::Duration;
use std::collections::{BTreeSet, VecDeque};
use std::error::Report;
use std::io;
use std::sync::nonpoison::Mutex;
use std::sync::{Arc, OnceLock};

use futures::future::{OptionFuture, join};
use futures::{FutureExt as _, Stream, StreamExt as _, TryStreamExt as _, stream};
use itertools::Either;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::errors::{ToolError, refuse};
use rasm_mcp::hub::resync;
use rasm_mcp::{McpError, Progress, client};
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{GetMeta as _, NotificationMetaObject, PingRequest, ProtocolVersion, ServerNotification, ServerPeerInfo, ServerResult, SubscribeRequestParams, SubscriptionFilter};
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, PeerRequestOptions, RequestHandle, ServiceRole, SubscriptionEnd};
use rmcp::transport::DynamicTransportError;
use rmcp::{ErrorData, Peer, RoleClient, ServiceError, ServiceExt as _};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{broadcast, watch};
use tokio::time::{self, Instant};
use tokio_util::sync::CancellationToken;

use super::errors::{Cause, Outage, ProxyError};
use super::relay::{Caller, Relay};
use super::upstream::Upstream;
use crate::command::{GRACE, Launch};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Activity {
    pub(super) callers: Vec<Arc<Caller>> = Vec::new(),
    responsive: BTreeSet<(String, Option<String>)> = BTreeSet::new(),

    idle_at: Instant,
    heard: Instant,
    pub(super) linger: Option<Duration> = Some(Duration::ZERO),
}

impl Activity {
    fn release(&mut self, caller: &Arc<Caller>) {
        self.callers.retain(|active| !Arc::ptr_eq(active, caller));
        self.idle_at = Instant::now();
    }
}

#[derive(Debug)]
pub(super) enum Termination {
    Retired,
    Failed(Arc<[Cause]>),
    Stopped,
}

#[derive(Debug)]
pub(super) struct Generation {
    pub(super) ready: OnceLock<(Peer<RoleClient>, Arc<ServerPeerInfo>)>,
    pub(super) launch: Mutex<Launch>,

    pub(super) activity: watch::Sender<Activity>,
    pub(super) stopping: CancellationToken,
    ended: watch::Sender<Option<Termination>>,
    failure: OnceLock<Arc<DynamicTransportError>>,

    pub(super) progress: ProgressDispatcher,
}

impl Generation {
    pub(super) fn new(stopping: CancellationToken) -> Arc<Self> {
        let now = Instant::now();
        Arc::new(Self {
            ready: OnceLock::new(),
            launch: Mutex::default(),
            activity: watch::Sender::new(Activity { idle_at: now, heard: now, .. }),
            stopping,
            ended: watch::Sender::new(None),
            failure: OnceLock::new(),
            progress: ProgressDispatcher::new(),
        })
    }

    // --- [LIFECYCLE]

    pub(super) async fn run(self: Arc<Self>, relay: Relay) {
        let _stop = self.stopping.drop_guard_ref();
        let startup = Instant::now()..time::sleep(relay.timeouts.startup_timeout).deadline();
        let spawned = self.stopping.run_until_cancelled(relay.command.spawn(&self.launch, startup.end)).await;
        let outcome = match spawned {
            Some(Ok((child, reader, writer))) => self.serve(&relay, startup, child, reader, writer).await,
            Some(Err(reason)) => Err(Arc::from([Cause::Launch { reason }])),
            None => Ok(()),
        };

        self.stopping.cancel();
        self.launch.with_mut(|held| held.pid = None);
        let ended = match outcome {
            _ if relay.stopping.is_cancelled() => Termination::Stopped,
            Ok(()) => Termination::Retired,
            Err(cause) => Termination::Failed(cause),
        };
        relay.finished(&self, &ended);
        drop(self.ended.send_replace(Some(ended)));
    }

    async fn serve(
        self: &Arc<Self>,
        relay: &Relay,
        startup: Range<Instant>,
        mut child: rasm_processes::Group,
        reader: impl AsyncRead + Send + Unpin + 'static,
        writer: impl AsyncWrite + Send + Unpin + 'static,
    ) -> Result<(), Arc<[Cause]>> {
        const TAIL: usize = 8;
        const LINE: u64 = 4 << 10;
        let mut tail = VecDeque::with_capacity(TAIL);
        let stderr = child.stderr().take().map(|stderr| {
            rasm_processes::streams::lines(stderr, LINE, |line| {
                tracing::debug!(line, "server stderr");
                tail.retain_back(TAIL - 1);
                tail.push_back(Box::from(line));
            })
        });

        let reaping = child.reap(GRACE, self.stopping.cancelled().map(|()| GRACE), OptionFuture::from(stderr)).inspect(|_| self.stopping.cancel());
        let (reaped, session) = join(reaping, self.session(relay, startup, reader, writer)).await;

        let status = reaped.as_ref().map_or_else(|error| Report::new(error).to_string(), |(status, _)| status.to_string());
        let exited = Cause::Exited { status, stderr: tail.into() };
        tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&exited), "server stopped");
        match (session, reaped) {
            (Ok(()), Ok(_)) => Ok(()),
            (Err(Some(fault)), _) => Err(Arc::from([fault, exited])),
            _ => Err(Arc::from([exited])),
        }
    }

    async fn session(
        self: &Arc<Self>,
        relay: &Relay,
        startup: Range<Instant>,
        reader: impl AsyncRead + Send + Unpin + 'static,
        writer: impl AsyncWrite + Send + Unpin + 'static,
    ) -> Result<(), Option<Cause>> {
        let _stop = self.stopping.drop_guard_ref();
        let lifecycle =
            ClientLifecycleMode::Auto { preferred_versions: ProtocolVersion::KNOWN_VERSIONS.iter().rev().cloned().collect(), legacy_version: Some(ProtocolVersion::LATEST_WITH_INITIALIZE) };
        let upstream = Upstream { directory: relay.command.directory.clone(), notifier: relay.notifier.clone(), generation: Arc::downgrade(self) };
        let connecting = client::connect(upstream.into_dyn(), Box::new(reader), Box::new(writer), lifecycle, self.stopping.clone());
        let running = time::timeout_at(startup.end, connecting)
            .await
            .map_err(|elapsed| Some(Cause::Handshake { reason: Box::new(Either::Left(elapsed)) }))?
            .map_err(|error| Some(Cause::Handshake { reason: Box::new(Either::Right(*error)) }))?;
        let info = running.peer_info().ok_or_else(|| Some(Cause::Handshake { reason: Box::new(Either::Right(ClientInitializeError::ExpectedInitResult(None))) }))?;
        let cost = startup.start.elapsed();
        tracing::debug!(protocol = %info.protocol_version, ?cost, "server linked");

        self.activity.send_modify(|held| {
            held.idle_at = Instant::now();
            held.heard = held.idle_at;
            held.linger = Some(relay.timeouts.linger(cost));
        });
        let peer = running.peer().clone();
        relay.state.send_modify(|held| {
            self.ready.get_or_init(|| (peer.clone(), info.clone()));
            held.last = Some((info, cost));
        });

        let run = async {
            let quit = running.waiting().await;
            self.stopping.cancel();
            tracing::debug!(?quit, "server link ended");
        };
        let closing = async {
            let _disconnect = self.stopping.drop_guard_ref();
            tokio::select! {
                biased;
                () = self.stopping.cancelled() => Err(self.failure.get().cloned().map(|reason| Cause::Transport { reason })),
                () = self.idle() => Ok(()),
                () = self.unresponsive(&peer) => Err(Some(Cause::Unresponsive)),
            }
        };
        join(run, closing).await.1
    }

    // --- [ACTIVITY]

    pub(super) fn available(&self) -> bool { !self.stopping.is_cancelled() && self.ready.get().is_some_and(|(peer, _)| !peer.is_transport_closed()) }

    pub(super) fn register(&self, caller: &Arc<Caller>) -> Option<((Peer<RoleClient>, Arc<ServerPeerInfo>), impl Send + use<>)> {
        let connection = self.ready.get()?;
        let admitted = self.activity.send_if_modified(|held| match held {
            active if !self.stopping.is_cancelled() => {
                active.callers.is_empty().then(|| active.heard = Instant::now());
                active.callers.push(caller.clone());
                true
            }
            _ => false,
        });
        admitted.then(|| {
            let registration = DropGuard::new((self.activity.clone(), caller.clone()), |(activity, caller)| {
                activity.send_modify(|held| held.release(&caller));
            });
            (connection.clone(), registration)
        })
    }

    pub(super) fn hear(&self) {
        self.activity.send_if_modified(|held| {
            held.heard = Instant::now();
            false
        });
    }

    pub(super) fn retire(&self) { self.activity.send_modify(|held| held.linger = None); }

    async fn idle(&self) {
        let deadline = |held: &Activity| held.callers.is_empty().then(|| held.idle_at.checked_add(held.linger.unwrap_or_default())).flatten();
        self.deadlines(deadline)
            .any(|at| {
                ready(self.activity.send_if_modified(|held| match deadline(held) {
                    Some(current) if current == at => {
                        self.stopping.cancel();
                        true
                    }
                    _ => false,
                }))
            })
            .await;
    }

    async fn unresponsive(&self, peer: &Peer<RoleClient>) {
        const QUIET: Duration = Duration::from_mins(2);
        const PING: Duration = Duration::from_mins(1);
        let deadline = |held: &Activity| (!held.callers.is_empty()).then(|| held.heard + QUIET);
        self.deadlines(deadline)
            .filter_map(|at| {
                let held = self.activity.borrow();
                ready((deadline(&held) == Some(at)).then(|| (held.heard, held.callers.iter().map(|caller| caller.key.clone()).collect::<Vec<_>>())))
            })
            .any(async |(heard, waiting)| {
                let retry_at = Instant::now() + PING;
                let sending = peer.send_cancellable_request(PingRequest::default().into(), PeerRequestOptions::default());
                let response = match time::timeout_at(retry_at, sending).await {
                    Ok(Ok(mut probe)) => {
                        probe.options.timeout = Some(retry_at.saturating_duration_since(Instant::now()));
                        probe.await_response().await
                    }
                    Ok(Err(error)) => Err(error),
                    Err(time::error::Elapsed { .. }) => Err(ServiceError::Timeout { timeout: PING }),
                };
                match response {
                    Ok(_) | Err(ServiceError::McpError(_)) => {
                        self.activity.send_modify(|held| {
                            held.responsive.extend(waiting);
                            held.heard = Instant::now();
                        });
                        false
                    }
                    Err(error) => {
                        let halted = {
                            let held = self.activity.borrow();
                            held.heard == heard && !held.callers.is_empty() && held.callers.iter().all(|caller| held.responsive.contains(&caller.key))
                        };
                        tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), halted, "server probe unanswered");
                        OptionFuture::from((!halted).then(|| time::sleep_until(retry_at))).await;
                        halted
                    }
                }
            })
            .await;
    }

    fn deadlines<D>(&self, deadline: D) -> impl Stream<Item = Instant> + Send + use<D>
    where D: Fn(&Activity) -> Option<Instant> + Copy + Send {
        stream::unfold((self.activity.subscribe(), deadline), async |(mut watched, due)| {
            let at = due(&watched.borrow_and_update());
            let fired = tokio::select! {
                Some(()) = OptionFuture::from(at.map(time::sleep_until)) => at,
                changed = watched.changed() => {
                    changed.ok()?;
                    None
                }
            };
            Some((fired, (watched, due)))
        })
        .filter_map(ready)
    }

    // --- [MESSAGES]

    pub(super) async fn receive(&self, handle: RequestHandle<RoleClient>, cancelled: &CancellationToken, progress: &Progress) -> Result<ServerResult, ServiceError> {
        const SILENCE: Duration = Duration::from_secs(30);
        let reports = self.progress.subscribe(handle.progress_token.clone()).await.map(|update| (update.progress, update.total, update.message));
        let silent = stream::once(time::sleep(SILENCE)).map(|()| (0.0, None, None));
        let reporting = stream::select(reports, silent).for_each(async |(value, total, message)| progress.report(value, total, message));
        let mut response = pin!(self.stopping.run_until_cancelled(answer(handle, cancelled.cancelled())));
        tokio::select! {
            biased;
            () = reporting => response.await,
            result = &mut response => result,
        }
        .unwrap_or(Err(ServiceError::TransportClosed))
    }

    pub(super) async fn refusal(&self, outage: Outage, error: ServiceError, cancelled: &CancellationToken) -> ErrorData {
        match error {
            ServiceError::TransportClosed => self.disconnected(outage, cancelled).await,
            ServiceError::TransportSend(error)
                if error
                    .error
                    .downcast_ref::<io::Error>()
                    .is_some_and(|source| matches!(source.kind(), io::ErrorKind::BrokenPipe | io::ErrorKind::ConnectionAborted | io::ErrorKind::ConnectionReset | io::ErrorKind::NotConnected)) =>
            {
                self.failure.get_or_init(|| Arc::new(error));
                self.disconnected(outage, cancelled).await
            }
            error => refuse(error),
        }
    }

    pub(super) async fn disconnected(&self, outage: Outage, cancelled: &CancellationToken) -> ErrorData {
        self.stopping.cancel();
        let mut ended = self.ended.subscribe();
        tokio::select! {
            biased;
            reason = ended.wait_for(Option::is_some) => match reason.as_deref() {
                Ok(Some(Termination::Failed(cause))) => ToolError(ProxyError::Unavailable { outage, cause }).into(),
                Ok(Some(Termination::Stopped)) if matches!(outage, Outage::Down) => McpError::Stopping.into(),
                Ok(Some(Termination::Retired | Termination::Stopped) | None) | Err(watch::error::RecvError { .. }) => ToolError(ProxyError::Unavailable { outage, cause: &[] }).into(),
            },
            () = cancelled.cancelled() => refuse(ServiceError::Cancelled { reason: None }),
        }
    }

    #[expect(deprecated, reason = "servers opened with initialize take resources/subscribe, which rmcp deprecates for subscriptions/listen")]
    pub(super) async fn follow(
        &self,
        (peer, info): &(Peer<RoleClient>, Arc<ServerPeerInfo>),
        notifier: &broadcast::Sender<ServerNotification>,
        filter: &SubscriptionFilter,
    ) -> Result<(), ServiceError> {
        let fan = |mut notification: ServerNotification| {
            let current = self.activity.borrow().linger.is_some();
            current.then(|| {
                *notification.get_meta_mut() = NotificationMetaObject::default();
                let _sent = notifier.send(notification);
            });
        };
        let filter = filter.supported_by(&info.capabilities);
        resync(&filter, []).for_each(fan);
        match filter {
            SubscriptionFilter { resource_subscriptions: uris, .. } if info.protocol_version.has_initialize() =>
                stream::iter(uris.into_iter().flatten()).then(|uri| peer.subscribe(SubscribeRequestParams::new(uri))).try_collect().await,
            filter if filter == SubscriptionFilter::default() => Ok(()),
            filter => {
                let next = async |mut subscribed: rmcp::service::Subscription| {
                    let notification = subscribed.next().await?;
                    match notification {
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
                stream::try_unfold(peer.listen(filter).await?, next).try_collect().await
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) async fn answer<R>(mut request: RequestHandle<R>, cancelled: impl Future<Output = ()>) -> Result<R::PeerResp, ServiceError>
where R: ServiceRole {
    tokio::select! {
        biased;
        received = &mut request.rx => received.map_err(|_| ServiceError::TransportClosed)?,
        () = cancelled => {
            request.options.timeout = Some(Duration::ZERO);
            request.await_response().await.map_err(|error| match error {
                ServiceError::Timeout { .. } => ServiceError::Cancelled { reason: None },
                other => other,
            })
        },
    }
}
