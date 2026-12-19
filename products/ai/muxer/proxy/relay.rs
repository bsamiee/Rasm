use core::future::{pending, ready};
use core::mem::{self, DropGuard};
use core::pin::pin;
use core::time::Duration;
use std::collections::BTreeSet;
use std::error::Report;
use std::io::{self, ErrorKind};
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use backon::{BackoffBuilder as _, ExponentialBuilder};
use futures::future::{OptionFuture, join};
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::errors::{ToolError, refuse};
use rasm_mcp::{HubService, McpError, Progress, uses_legacy_lifecycle};
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResponse, CallToolResult, CancelTaskParams, CancelTaskRequest, ClientRequest, CompleteRequest, CompleteRequestParams, CompleteResult,
    CustomRequest, CustomResult, DEFAULT_MRTR_MAX_ROUNDS, DiscoverResult, GetMeta as _, GetPromptRequest, GetPromptRequestParams, GetPromptResponse, GetPromptResult, GetSkillRequest,
    GetSkillRequestParams, GetSkillResult, GetTaskParams, GetTaskRequest, GetTaskResult, InitializeRequestParams, InitializeResult, ListPromptsRequest, ListPromptsResult,
    ListResourceTemplatesRequest, ListResourceTemplatesResult, ListResourcesRequest, ListResourcesResult, ListSkillsRequest, ListSkillsResult, ListToolsRequest, ListToolsResult,
    PaginatedRequestParams, PingRequest, ReadResourceDirectoryRequest, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequest, ReadResourceRequestParams,
    ReadResourceResponse, ReadResourceResult, RequestMetaObject, ResultType, ServerConfig, ServerNotification, ServerResult, SubscriptionFilter, UpdateTaskParams, UpdateTaskRequest,
};
use rmcp::service::{PeerRequestOptions, RequestContext};
use rmcp::{ErrorData, Peer, RoleClient, RoleServer, ServerHandler, ServiceError};
use tokio::sync::{Notify, broadcast, mpsc, watch};
use tokio::time::{self, Instant};

use super::{Callback, Caller, Cause, Outage, ProxyError, RouteRefusal, Server, State, Termination, Uplink, answer};
use crate::command::{Command, Launch};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Relay {
    pub(super) command: Command,
    pub(super) launch: Mutex<Launch>,
    pub(super) state: watch::Sender<State>,
    pub(super) demand: Notify,
    pub(super) notifier: broadcast::Sender<ServerNotification>,
}

impl Relay {
    // --- [STATE]

    async fn reach<T>(&self, mut take: impl FnMut(&mut State) -> Option<T>) -> Result<T, ErrorData> {
        let woken = stream::once(ready(())).chain(stream::unfold(self.state.subscribe(), async |mut state| {
            state.changed().await.ok()?;
            Some(((), state))
        }));
        let reached = woken.filter_map(|()| {
            let mut taken = None;
            self.state.send_if_modified(|held| {
                let (result, changed) = match &held.server {
                    Server::Up { .. } => {
                        let found = take(held);
                        let changed = found.is_some();
                        (found.map(Ok), changed)
                    }
                    Server::Down { cause } => (Some(Err(ToolError(ProxyError::Unavailable { outage: Outage::Down, cause }).into())), false),
                    Server::Idle { .. } => {
                        held.server = Server::Starting;
                        self.demand.notify_one();
                        (None, true)
                    }
                    Server::Starting => (None, false),
                    Server::Stopped => (Some(Err(McpError::Stopping.into())), false),
                };
                taken = result;
                changed
            });
            ready(taken)
        });
        pin!(reached).next().await.unwrap_or_else(|| Err(McpError::Stopping.into()))
    }

    pub(super) fn hear(&self) {
        self.state.send_if_modified(|held| {
            held.heard = Instant::now();
            false
        });
    }

    pub(super) fn caller(&self, method: &str) -> Result<mpsc::Sender<Callback>, ErrorData> {
        let routed = match &self.state.borrow().calls {
            [caller] => caller.callbacks.clone().ok_or(RouteRefusal::InputRequired),
            [] => Err(RouteRefusal::Idle),
            [_, _, ..] => Err(RouteRefusal::CallerAmbiguous),
        };
        routed.map_err(|reason| ToolError(ProxyError::Unrouted { method: method.to_owned(), reason }).into())
    }

    pub(super) async fn retired(&self) -> bool {
        let woken = stream::unfold(self.state.subscribe(), async |mut state| {
            let at = state.borrow_and_update().due();
            let awoken = tokio::select! {
                Some(()) = OptionFuture::from(at.map(time::sleep_until)) => Ok(()),
                changed = state.changed() => changed,
            };
            awoken.ok()?;
            Some(((), state))
        });
        woken
            .any(|()| {
                ready(self.state.send_if_modified(|held| match held.due() {
                    Some(at) if at <= Instant::now() => {
                        held.server = Server::Idle { cause: None };
                        true
                    }
                    Some(_) | None => false,
                }))
            })
            .await
    }

    pub(super) async fn halted(&self, peer: &Peer<RoleClient>) -> bool {
        const QUIET: Duration = Duration::from_mins(2);
        const PING: Duration = Duration::from_mins(1);
        let keys = |calls: &[Arc<Caller>]| calls.iter().map(|caller| caller.key.clone()).collect::<BTreeSet<_>>();
        let quiet = stream::unfold(self.state.subscribe(), async |mut state| {
            let heard = state.wait_for(|held| !held.calls.is_empty()).await.ok()?.heard;
            let lapsed = match time::timeout_at(heard + QUIET, state.changed()).await {
                Ok(changed) => {
                    changed.ok()?;
                    None
                }
                Err(time::error::Elapsed { .. }) => {
                    let held = state.borrow_and_update();
                    (held.heard == heard && !held.calls.is_empty()).then(|| (heard, keys(&held.calls)))
                }
            };
            Some((lapsed, state))
        });
        quiet
            .filter_map(ready)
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
                        self.state.send_modify(|held| {
                            held.responsive.extend(waiting);
                            held.heard = Instant::now();
                        });
                        false
                    }
                    Err(unanswered) => {
                        let halted = {
                            let held = self.state.borrow();
                            held.heard == heard && !held.calls.is_empty() && waiting.is_subset(&held.responsive)
                        };
                        tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&unanswered), halted, "server probe unanswered");
                        OptionFuture::from((!halted).then(|| time::sleep_until(retry_at))).await;
                        halted
                    }
                }
            })
            .await
    }

    pub(super) async fn backoff(&self, cause: Arc<NEVec<Cause>>) {
        const CEILING: Duration = Duration::from_mins(5);
        const RESTART: ExponentialBuilder = ExponentialBuilder::new().with_min_delay(Duration::from_secs(1)).with_max_delay(CEILING).without_max_times();
        let failures = self.state.borrow().failures;
        let delay = RESTART.build().enumerate().find_map(|(attempt, delay)| (attempt == failures || delay == CEILING).then_some(delay)).unwrap_or(CEILING);
        tracing::debug!({ EXCEPTION_MESSAGE } = %cause.iter().format(", "), failures, ?delay, "server down");
        self.state.send_modify(|held| {
            held.server = Server::Down { cause: cause.clone() };
            held.failures = failures.saturating_add(1);
        });
        time::sleep(delay).await;
        self.state.send_modify(|held| held.server = Server::Idle { cause: Some(cause) });
    }

    pub(super) fn follow(&self, filter: SubscriptionFilter) -> impl Future<Output = ()> + Send + 'static + use<> {
        fn newer(held: &State, previous: Option<&watch::Receiver<Option<Termination>>>) -> bool { held.serving().is_some_and(|uplink| previous.is_none_or(|ended| !ended.same_channel(&uplink.ended))) }
        let notifier = self.notifier.clone();
        let uplinks = stream::unfold((self.state.subscribe(), None), async |(mut state, previous): (_, Option<watch::Receiver<_>>)| {
            let uplink = state.wait_for(|held| newer(held, previous.as_ref())).await.ok()?.serving().cloned()?;
            let ended = uplink.ended.clone();
            Some((uplink, (state, Some(ended))))
        });
        uplinks.for_each(move |uplink: Arc<Uplink>| {
            let stopping = uplink.stopping.clone();
            let followed = uplink.follow(notifier.clone(), filter.clone()).unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server subscription failed"));
            stopping.run_until_cancelled_owned(followed).map(drop)
        })
    }

    // --- [FORWARDING]

    async fn forward(&self, mut incoming: ClientRequest, context: RequestContext<RoleServer>) -> Result<ServerResult, ErrorData> {
        const PACING: ExponentialBuilder = ExponentialBuilder::new().with_min_delay(Duration::from_millis(50)).with_max_delay(Duration::from_millis(250)).with_max_times(DEFAULT_MRTR_MAX_ROUNDS);
        const SILENCE: Duration = Duration::from_secs(30);
        *incoming.get_meta_mut() = context.meta.clone();
        let target = match &incoming {
            ClientRequest::CallToolRequest(call) => Some(&*call.params.name),
            ClientRequest::GetPromptRequest(prompt) => Some(prompt.params.name.as_str()),
            ClientRequest::ReadResourceRequest(read) => Some(read.params.uri.as_str()),
            _ => None,
        };
        let initialized = uses_legacy_lifecycle(&context);
        let bridge = target.is_some() && initialized;
        let (dispatch, callbacks) = initialized.then(|| mpsc::channel(1)).unzip();
        let caller = Arc::new(Caller { callbacks: dispatch, key: (incoming.method().to_owned(), target.map(str::to_owned)) });
        let admitted = self.reach(|held| {
            let uplink = held.serving().cloned()?;
            held.calls.is_empty().then(|| held.heard = Instant::now());
            held.calls.push(caller.clone());
            Some(uplink)
        });
        let uplink = context.ct.run_until_cancelled(admitted).await.ok_or_else(|| refuse(ServiceError::Cancelled { reason: None }))??;
        let uplink = DropGuard::new(uplink, |_| {
            self.state.send_if_modified(|held| {
                held.calls.iter().position(|call| Arc::ptr_eq(call, &caller)).is_some_and(|index| {
                    drop(held.calls.swap_remove(index));
                    held.touched = Instant::now();
                    true
                })
            });
        });
        let meta =
            context.client_info().zip(context.client_capabilities()).map(|(client, capabilities)| RequestMetaObject::with_client_context(uplink.info.protocol_version.clone(), client, capabilities));
        let disconnected = async |outage| {
            let mut ended = uplink.ended.clone();
            tokio::select! {
                biased;
                reason = ended.wait_for(Option::is_some) => match reason.as_deref() {
                    Ok(Some(Termination::Failed(cause))) => ToolError(ProxyError::Unavailable { outage, cause }).into(),
                    Ok(Some(Termination::Stopped)) => McpError::Stopping.into(),
                    Ok(Some(Termination::Retired) | None) | Err(watch::error::RecvError { .. }) => ToolError(ProxyError::Lost).into(),
                },
                () = context.ct.cancelled() => refuse(ServiceError::Cancelled { reason: None }),
            }
        };
        let progress = Progress::default();
        let exchange = async |request: ClientRequest| {
            let options = meta.clone().into_iter().fold(PeerRequestOptions::default(), PeerRequestOptions::with_meta);
            let opened = tokio::select! {
                biased;
                () = context.ct.cancelled() => Err(ServiceError::Cancelled { reason: None }),
                () = uplink.stopping.cancelled() => Err(ServiceError::TransportClosed),
                opened = uplink.peer.send_cancellable_request(request, options) => opened,
            };
            let (outage, received) = match opened {
                Ok(handle) => {
                    let updates = uplink.progress.subscribe(handle.progress_token.clone()).await.map(|update| (update.progress, update.total, update.message));
                    let silent = stream::once(time::sleep(SILENCE)).map(|()| (0.0, None, None));
                    let reported = stream::select(updates, silent).map(|(value, total, message)| progress.report(value, total, message)).for_each(ready);
                    let received = tokio::select! {
                        biased;
                        unending = reported.then(|()| pending()) => unending,
                        received = answer(handle, context.ct.cancelled()) => received,
                        () = uplink.stopping.cancelled() => Err(ServiceError::TransportClosed),
                    };
                    (Outage::Dropped, received)
                }
                Err(error) => (Outage::Down, Err(error)),
            };
            match received {
                Ok(result) => {
                    self.state.send_if_modified(|held| {
                        held.heard = Instant::now();
                        mem::take(&mut held.failures) > 0
                    });
                    Ok(result)
                }
                Err(ServiceError::McpError(refused)) => {
                    self.hear();
                    Err(refused)
                }
                Err(ServiceError::TransportClosed) => {
                    uplink.stopping.cancel();
                    Err(disconnected(outage).await)
                }
                Err(ServiceError::TransportSend(error))
                    if error
                        .error
                        .downcast_ref::<io::Error>()
                        .is_some_and(|source| matches!(source.kind(), ErrorKind::BrokenPipe | ErrorKind::ConnectionAborted | ErrorKind::ConnectionReset | ErrorKind::NotConnected)) =>
                {
                    uplink.failure.get_or_init(|| Arc::new(error));
                    uplink.stopping.cancel();
                    Err(disconnected(outage).await)
                }
                Err(error) => Err(refuse(error)),
            }
        };
        let resume = async |mut request: ClientRequest, required, pause| {
            let round = context.ct.child_token();
            let result = {
                let mut resumed = pin!(Caller::resume(&context.peer, &mut request, required, pause, &round));
                tokio::select! {
                    biased;
                    () = uplink.stopping.cancelled() => {
                        round.cancel();
                        resumed.await.unwrap_or_else(|error| tracing::debug!(error = %error.message, "closing input round"));
                        Err(disconnected(Outage::Dropped).await)
                    }
                    result = &mut resumed => result,
                }
            };
            result.map(|()| request)
        };
        let advance = async |request: ClientRequest, pause| match exchange(request.clone()).await {
            Ok(ServerResult::InputRequiredResult(required)) => resume(request, required, pause).await.map_err(Err),
            answered => Err(answered),
        };
        let finished = context.ct.child_token();
        let served = async {
            if bridge {
                stream::iter(PACING.build().map(Ok))
                    .try_fold(incoming, advance)
                    .await
                    .err()
                    .unwrap_or_else(|| Err(refuse(ServiceError::InputRequiredRoundsExceeded { max_rounds: DEFAULT_MRTR_MAX_ROUNDS })))
            } else {
                exchange(incoming).await
            }
        };
        let served = progress.relay(&context, served.inspect(|_| finished.cancel()));
        let (peer, stopping) = (&context.peer, &finished);
        let callbacks = OptionFuture::from(callbacks.map(async move |mut queued| {
            stream::poll_fn(|task| queued.poll_recv(task)).take_until(stopping.cancelled()).for_each_concurrent(None, |callback: Callback| callback.reply(peer, stopping)).await;
        }));
        let (result, _) = Box::pin(join(served, callbacks)).await;
        let mut result = result?;
        let discriminator = match (uplink.info.protocol_version.has_initialize(), &mut result) {
            (
                true,
                ServerResult::CallToolResult(CallToolResult { result_type, .. })
                | ServerResult::CompleteResult(CompleteResult { result_type, .. })
                | ServerResult::GetPromptResult(GetPromptResult { result_type, .. })
                | ServerResult::GetSkillResult(GetSkillResult { result_type, .. })
                | ServerResult::ListPromptsResult(ListPromptsResult { result_type, .. })
                | ServerResult::ListResourceTemplatesResult(ListResourceTemplatesResult { result_type, .. })
                | ServerResult::ListResourcesResult(ListResourcesResult { result_type, .. })
                | ServerResult::ListSkillsResult(ListSkillsResult { result_type, .. })
                | ServerResult::ListToolsResult(ListToolsResult { result_type, .. })
                | ServerResult::ReadResourceResult(ReadResourceResult { result_type, .. }),
            ) => Some(result_type),
            _ => None,
        };
        discriminator.map(|held| held.get_or_insert(ResultType::COMPLETE));
        Ok(result)
    }
}

macro_rules! forward {
    (@optional $request:ident, $params:ident) => { $request { params: $params, ..Default::default() } };
    (@$build:ident $request:ident, $params:ident) => { $request::$build($params) };
    (@()) => { drop };
    (@$answer:ident) => { Into::into };
    ($($method:ident($params:ty) $build:ident $request:ident -> $answer:tt { $($variant:ident),+ };)*) => {$(
        async fn $method(&self, request: $params, context: RequestContext<RoleServer>) -> Result<$answer, ErrorData> {
            match self.forward(ClientRequest::$request(forward!(@$build $request, request)), context).await? {
                $(ServerResult::$variant(result) => Ok(result).map(forward!(@$answer)),)+
                _ => Err(refuse(ServiceError::UnexpectedResponse)),
            }
        }
    )*};
}

impl ServerHandler for Relay {
    forward! {
        complete(CompleteRequestParams) new CompleteRequest -> CompleteResult { CompleteResult };
        get_prompt(GetPromptRequestParams) new GetPromptRequest -> GetPromptResponse { GetPromptResult, InputRequiredResult };
        list_prompts(Option<PaginatedRequestParams>) optional ListPromptsRequest -> ListPromptsResult { ListPromptsResult };
        list_resources(Option<PaginatedRequestParams>) optional ListResourcesRequest -> ListResourcesResult { ListResourcesResult };
        list_resource_templates(Option<PaginatedRequestParams>) optional ListResourceTemplatesRequest -> ListResourceTemplatesResult { ListResourceTemplatesResult };
        read_resource(ReadResourceRequestParams) new ReadResourceRequest -> ReadResourceResponse { ReadResourceResult, InputRequiredResult };
        call_tool(CallToolRequestParams) new CallToolRequest -> CallToolResponse { CallToolResult, CreateTaskResult, InputRequiredResult };
        list_tools(Option<PaginatedRequestParams>) optional ListToolsRequest -> ListToolsResult { ListToolsResult };
        get_task(GetTaskParams) new GetTaskRequest -> GetTaskResult { GetTaskResult };
        update_task(UpdateTaskParams) new UpdateTaskRequest -> () { TaskAckResult, EmptyResult };
        cancel_task(CancelTaskParams) new CancelTaskRequest -> () { TaskAckResult, EmptyResult };
        list_skills(Option<PaginatedRequestParams>) optional ListSkillsRequest -> ListSkillsResult { ListSkillsResult };
        get_skill(GetSkillRequestParams) new GetSkillRequest -> GetSkillResult { GetSkillResult };
        read_resource_directory(ReadResourceDirectoryRequestParams) new ReadResourceDirectoryRequest -> ReadResourceDirectoryResult { ListResourcesResult };
        on_custom_request(CustomRequest) from CustomRequest -> CustomResult { CustomResult };
    }

    async fn initialize(&self, request: InitializeRequestParams, context: RequestContext<RoleServer>) -> Result<InitializeResult, ErrorData> {
        let initialize = async {
            self.reach(|held| held.serving().map(|_| ())).await?;
            context.peer.set_peer_info(request.clone());
            self.negotiate_initialize(&request)
        };
        context.ct.run_until_cancelled(initialize).await.unwrap_or_else(|| Err(refuse(ServiceError::Cancelled { reason: None })))
    }

    async fn discover(&self, context: RequestContext<RoleServer>) -> Result<DiscoverResult, ErrorData> {
        let discover = async {
            self.reach(|held| held.serving().map(|_| ())).await?;
            Ok(DiscoverResult::from_server_info(self.supported_protocol_versions().into_owned(), self.get_info()))
        };
        context.ct.run_until_cancelled(discover).await.unwrap_or_else(|| Err(refuse(ServiceError::Cancelled { reason: None })))
    }

    fn get_info(&self) -> ServerConfig {
        self.state.borrow().last.as_ref().map_or_default(|(info, _)| {
            let server = info.server_info.clone().unwrap_or_else(|| rasm_mcp::implementation!());
            let mut config = ServerConfig::new(info.capabilities.clone()).with_server_info(server);
            config.capabilities.logging = None;
            config.instructions.clone_from(&info.instructions);
            config.meta.clone_from(&info.meta);
            config
        })
    }
}

impl HubService for Relay {
    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError> { Ok(self.follow(SubscriptionFilter::builder().resource_subscription(uri).build())) }
}
