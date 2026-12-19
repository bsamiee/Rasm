use core::pin::pin;
use core::time::Duration;
use std::collections::VecDeque;
use std::error::Report;
use std::io;
use std::sync::{Arc, OnceLock};

use futures::future::{OptionFuture, join, maybe_done};
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use itertools::Either;
use rasm_mcp::errors::{ToolError, refuse};
use rasm_mcp::hub::resync;
use rasm_mcp::{Hub, McpError, Progress};
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{GetMeta as _, NotificationMetaObject, ProtocolVersion, ServerNotification, ServerPeerInfo, ServerResult, SubscribeRequestParams, SubscriptionFilter};
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, RequestHandle, ServiceRole, Subscription, SubscriptionEnd, serve_client_with_lifecycle_and_ct};
use rmcp::transport::DynamicTransportError;
use rmcp::{ErrorData, Peer, RoleClient, ServiceError};
use tokio::sync::{broadcast, oneshot, watch};
use tokio::time::{self, Instant};
use tokio_util::sync::CancellationToken;

use super::errors::{Cause, Exit, Outage, ProxyError};
use super::relay::Relay;
use super::upstream::Upstream;
use super::{Server, Termination};
use crate::command::{GRACE, Timeouts};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Generation {
    pub(super) peer: Peer<RoleClient>,
    pub(super) info: Arc<ServerPeerInfo>,
    pub(super) stopping: CancellationToken,
    ended: watch::Receiver<Option<Termination>>,
    failure: OnceLock<Arc<DynamicTransportError>>,
    progress: ProgressDispatcher,
}

impl Generation {
    pub(super) async fn run(hub: &Arc<Hub<Relay>>, timeouts: Timeouts, stop: CancellationToken, ended: watch::Receiver<Option<Termination>>) -> Result<(), Arc<[Cause]>> {
        const TAIL: usize = 8;
        const LINE: u64 = 4 << 10;
        let relay = hub.service();
        let started = Instant::now();
        relay.state.send_modify(|held| {
            held.server = Server::Starting;
            held.starts = held.starts.saturating_add(1);
        });
        match stop.run_until_cancelled(relay.command.spawn(&relay.launch)).await {
            None => Ok(()),
            Some(spawned) => {
                let (mut child, reader, writer) = spawned.map_err(|error| Arc::from([Cause::Exited(Exit { status: Report::new(&error).to_string().into(), stderr: Vec::new() })]))?;
                let (mut tail, stderr) = (VecDeque::new(), child.stderr().take());
                let lifecycle = ClientLifecycleMode::Auto {
                    preferred_versions: Vec::from_iter(ProtocolVersion::KNOWN_VERSIONS.iter().rev().cloned()),
                    legacy_version: Some(ProtocolVersion::LATEST_WITH_INITIALIZE),
                };
                let progress = ProgressDispatcher::new();
                let connecting = serve_client_with_lifecycle_and_ct(Upstream { hub: hub.clone(), stopping: stop.clone(), progress: progress.clone() }, (reader, writer), lifecycle, stop.clone());
                let mut session = pin!(maybe_done(async {
                    let _ended = stop.drop_guard_ref();
                    let opened = match time::timeout(timeouts.startup_timeout, connecting).await {
                        Ok(Ok(running)) => running.peer_info().zip(Some(running)).ok_or(Either::Right(ClientInitializeError::ExpectedInitResult(None))),
                        Ok(Err(refused)) => Err(Either::Right(refused)),
                        Err(elapsed) => Err(Either::Left(elapsed)),
                    };
                    let (info, running) = opened.map_err(|reason| Some(Cause::Handshake { reason: Box::new(reason) }))?;
                    let cost = started.elapsed();
                    tracing::debug!(protocol = %info.protocol_version, ?cost, "server linked");
                    let uplink = Arc::new(Self { peer: running.peer().clone(), info, stopping: stop.clone(), ended, failure: OnceLock::new(), progress });
                    relay.state.send_modify(|held| {
                        held.last = Some((uplink.info.clone(), cost));
                        held.server = Server::Up { uplink: uplink.clone(), linger: Some(timeouts.linger(cost)) };
                        held.touched = Instant::now();
                        held.heard = held.touched;
                    });
                    let waiting = async {
                        let _stop = stop.drop_guard_ref();
                        let quit = running.waiting().await;
                        tracing::debug!(?quit, "server link ended");
                    };
                    join(waiting, uplink.closing(relay)).await.1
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
                let status = reaped.as_ref().map_or_else(|error| Report::new(error).to_string(), |(status, _)| status.to_string());
                let exit = Exit { status: status.into(), stderr: tail.into() };
                tracing::debug!(status = %exit.status, stderr = ?exit.stderr, "server stopped");
                match (session.as_mut().take_output(), reaped) {
                    (Some(Ok(())), Ok(_)) => Ok(()),
                    (Some(Err(Some(fault))), _) => Err(Arc::from([fault, Cause::Exited(exit)])),
                    _ => Err(Arc::from([Cause::Exited(exit)])),
                }
            }
        }
    }

    async fn closing(&self, relay: &Relay) -> Result<(), Option<Cause>> {
        let _stop = self.stopping.drop_guard_ref();
        tokio::select! {
            biased;
            () = self.stopping.cancelled() => Err(self.failure.get().cloned().map(|reason| Cause::Transport { reason })),
            () = relay.retired() => Ok(()),
            true = relay.halted(&self.peer) => Err(Some(Cause::Unresponsive)),
        }
    }

    pub(super) async fn receive(&self, handle: RequestHandle<RoleClient>, cancelled: &CancellationToken, progress: &Progress) -> Result<ServerResult, ServiceError> {
        const SILENCE: Duration = Duration::from_secs(30);
        let reports = self.progress.subscribe(handle.progress_token.clone()).await.map(|update| (update.progress, update.total, update.message));
        let silent = stream::once(time::sleep(SILENCE)).map(|()| (0.0, None, None));
        let reporting = stream::select(reports, silent).for_each(async |(value, total, message)| progress.report(value, total, message));
        let mut response = pin!(async {
            tokio::select! {
                biased;
                result = answer(handle, cancelled.cancelled()) => result,
                () = self.stopping.cancelled() => Err(ServiceError::TransportClosed),
            }
        });
        tokio::select! {
            biased;
            () = reporting => response.await,
            result = &mut response => result,
        }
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
        let mut ended = self.ended.clone();
        tokio::select! {
            biased;
            reason = ended.wait_for(Option::is_some) => match reason.as_deref() {
                Ok(Some(Termination::Failed(cause))) => ToolError(ProxyError::Unavailable { outage, cause }).into(),
                Ok(Some(Termination::Stopped)) => McpError::Stopping.into(),
                Ok(Some(Termination::Retired) | None) | Err(watch::error::RecvError { .. }) => ToolError(ProxyError::Lost).into(),
            },
            () = cancelled.cancelled() => refuse(ServiceError::Cancelled { reason: None }),
        }
    }

    #[expect(deprecated, reason = "servers opened with initialize take resources/subscribe, which rmcp deprecates for subscriptions/listen")]
    pub(super) async fn follow(&self, notifier: &broadcast::Sender<ServerNotification>, filter: &SubscriptionFilter) -> Result<(), ServiceError> {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) async fn answer<R>(mut request: RequestHandle<R>, cancelled: impl Future<Output = ()>) -> Result<R::PeerResp, ServiceError>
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
