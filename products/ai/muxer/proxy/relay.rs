use core::future::{pending, ready};
use core::mem::{self, DropGuard};
use core::pin::pin;
use core::time::Duration;
use std::error::Report;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use backon::{BackoffBuilder as _, ExponentialBackoff, ExponentialBuilder};
use futures::future::{BoxFuture, OptionFuture};
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, stream};
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::{HubService, McpError, Progress, ToolError, refuse, uses_legacy_lifecycle};
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResponse, CallToolResult, CancelTaskParams, CancelTaskRequest, CancelledNotificationParam, ClientRequest, CompleteRequest, CompleteRequestParams,
    CompleteResult, CustomRequest, CustomResult, DEFAULT_MRTR_MAX_ROUNDS, DiscoverResult, GetMeta as _, GetPromptRequest, GetPromptRequestParams, GetPromptResponse, GetPromptResult, GetSkillRequest,
    GetSkillRequestParams, GetSkillResult, GetTaskParams, GetTaskRequest, GetTaskResult, InitializeRequestParams, InitializeResult, ListPromptsRequest, ListPromptsResult,
    ListResourceTemplatesRequest, ListResourceTemplatesResult, ListResourcesRequest, ListResourcesResult, ListSkillsRequest, ListSkillsResult, ListToolsRequest, ListToolsResult,
    PaginatedRequestParams, PingRequest, ReadResourceDirectoryRequest, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequest, ReadResourceRequestParams,
    ReadResourceResponse, ReadResourceResult, RequestMetaObject, ResultType, ServerConfig, ServerNotification, ServerResult, SubscriptionFilter, UpdateTaskParams, UpdateTaskRequest,
};
use rmcp::service::{PeerRequestOptions, RequestContext, RequestHandle};
use rmcp::{ErrorData, Peer, RoleClient, RoleServer, ServerHandler, ServiceError};
use tokio::sync::{Notify, broadcast, watch};
use tokio::time::{self, Instant};

use super::{Caller, Cause, IdleTimeout, Outage, ProxyError, RouteRefusal, Server, State, Uplink};
use crate::command::{Command, Launch};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Relay {
    pub(super) command: Command,
    pub(super) idle: IdleTimeout,
    pub(super) launch: Mutex<Launch>,
    pub(super) state: watch::Sender<State>,
    pub(super) demand: Notify,
    pub(super) progress: ProgressDispatcher,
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
                let found = take(held);
                let modified = found.is_some();
                taken = found;
                modified
            });
            ready(taken.map(Ok).or_else(|| match &self.state.borrow().server {
                Server::Down { cause } => Some(Err(ErrorData::from(ToolError(ProxyError::Unavailable { outage: Outage::Down, cause: cause.clone() })))),
                Server::Idle { .. } => {
                    self.demand.notify_one();
                    None
                }
                Server::Starting | Server::Up { .. } => None,
                Server::Stopped => Some(Err(McpError::Stopping.into())),
            }))
        });
        pin!(reached).next().await.unwrap_or_else(|| Err(McpError::Stopping.into()))
    }

    pub(super) fn hear(&self) {
        self.state.send_if_modified(|held| {
            held.heard = Instant::now();
            false
        });
    }

    pub(super) fn caller(&self, method: &str) -> Result<Peer<RoleServer>, ErrorData> {
        let routed = match &self.state.borrow().calls {
            [caller] if caller.initialized => Ok(caller.peer.clone()),
            [_] => Err(RouteRefusal::InputRequired),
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
        let quiet = stream::unfold(self.state.subscribe(), async |mut state| {
            let (silence, waiting) = state.wait_for(|held| !held.calls.is_empty()).await.ok()?.waiting();
            let lapsed = match time::timeout(QUIET.saturating_sub(silence), state.changed()).await {
                Ok(Ok(()) | Err(watch::error::RecvError { .. })) => None,
                Err(time::error::Elapsed { .. }) => Some(waiting),
            };
            Some((lapsed, state))
        });
        let pinged = quiet.filter_map(ready).then(async |waiting| {
            let pinging = peer.send_request_with_option(PingRequest::default().into(), PeerRequestOptions::with_timeout(PING));
            (pinging.and_then(RequestHandle::await_response).await, waiting)
        });
        let verdicts = pinged.filter_map(|(answer, waiting)| {
            ready(match answer {
                Ok(_) | Err(ServiceError::McpError(_)) => {
                    self.state.send_modify(|held| {
                        held.responsive.extend(waiting);
                        held.heard = Instant::now();
                    });
                    None
                }
                Err(unanswered) => {
                    let halted = waiting.is_subset(&self.state.borrow().responsive);
                    tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&unanswered), halted, "server probe unanswered");
                    Some(halted)
                }
            })
        });
        verdicts.any(ready).await
    }

    pub(super) async fn backoff(&self, cause: NEVec<Cause>) {
        const RESTART: ExponentialBuilder = ExponentialBuilder::new().with_min_delay(Duration::from_secs(1)).with_max_delay(Duration::from_mins(5)).without_max_times();
        let failures = self.state.borrow().failures;
        let delay = RESTART.build().nth(failures).unwrap_or_default();
        tracing::debug!({ EXCEPTION_MESSAGE } = %cause.iter().format(", "), failures, ?delay, "server down");
        self.state.send_modify(|held| {
            held.server = Server::Down { cause: cause.clone() };
            held.failures = failures.saturating_add(1);
        });
        time::sleep(delay).await;
        self.state.send_modify(|held| held.server = Server::Idle { cause: Some(cause) });
    }

    pub(super) fn follow(&self, filter: SubscriptionFilter) -> impl Future<Output = ()> + Send + 'static {
        let notifier = self.notifier.clone();
        let uplinks = stream::unfold((self.state.subscribe(), None), async |(mut state, kept)| {
            let uplink = state.wait_for(|held| held.started() > kept).await.ok()?.serving().cloned()?;
            let start = Some(uplink.start);
            Some((uplink, (state, start)))
        });
        uplinks
            .then(move |uplink| uplink.follow(notifier.clone(), filter.clone()))
            .for_each(async |ended| ended.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server subscription failed")))
    }

    // --- [FORWARDING]

    async fn forward(&self, mut incoming: ClientRequest, context: RequestContext<RoleServer>) -> Result<ServerResult, ErrorData> {
        const PACING: ExponentialBuilder = ExponentialBuilder::new().with_min_delay(Duration::from_millis(50)).with_max_delay(Duration::from_millis(250)).with_max_times(DEFAULT_MRTR_MAX_ROUNDS);
        fn exchanged<'round>(
            relay: &'round Relay,
            caller: &'round Caller,
            uplink: &'round Uplink,
            context: &'round RequestContext<RoleServer>,
            progress: &'round Progress,
            mut request: ClientRequest,
            mut pacing: ExponentialBackoff,
        ) -> BoxFuture<'round, Result<ServerResult, ErrorData>> {
            const SILENCE: Duration = Duration::from_secs(30);
            async move {
                let pause = pacing.next().ok_or_else(|| refuse(ServiceError::InputRequiredRoundsExceeded { max_rounds: DEFAULT_MRTR_MAX_ROUNDS }))?;
                let stated = context.client_info().zip(context.client_capabilities());
                let meta = stated.map(|(client, capabilities)| RequestMetaObject::with_client_context(uplink.info.protocol_version.clone(), client, capabilities));
                let opened = uplink.peer.send_cancellable_request(request.clone(), meta.into_iter().fold(PeerRequestOptions::no_options(), PeerRequestOptions::with_meta)).await;
                let outage = if opened.is_ok() { Outage::Dropped } else { Outage::Down };
                let received = try bikeshed Result<ServerResult, ServiceError> {
                    let handle = opened?;
                    let (peer, id) = (handle.peer.clone(), handle.id.clone());
                    let updates = relay.progress.subscribe(handle.progress_token.clone()).await.map(|update| (update.progress, update.total, update.message));
                    let silent = stream::once(time::sleep(SILENCE)).map(|()| (0.0, None, None));
                    let reported = stream::select(updates, silent).map(|(value, total, message)| progress.report(value, total, message)).for_each(ready);
                    tokio::select! {
                        biased;
                        unending = reported.then(|()| pending()) => unending,
                        received = handle.await_response() => received,
                        () = context.ct.cancelled() => peer.notify_cancelled(CancelledNotificationParam::new(Some(id), None)).await.and(Err(ServiceError::Cancelled { reason: None })),
                    }?
                };
                let received = received.inspect(|_| {
                    relay.state.send_if_modified(|held| {
                        held.heard = Instant::now();
                        mem::take(&mut held.failures) > 0
                    });
                });
                match received {
                    Ok(ServerResult::InputRequiredResult(required)) if caller.initialized => {
                        caller.resume(&mut request, required, pause).await?;
                        exchanged(relay, caller, uplink, context, progress, request, pacing).await
                    }
                    Ok(mut answer) => {
                        let discriminator = match (uplink.info.protocol_version.has_initialize(), &mut answer) {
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
                        discriminator.into_iter().for_each(|held| *held = held.take().or(Some(ResultType::COMPLETE)));
                        Ok(answer)
                    }
                    Err(ServiceError::McpError(refused)) => {
                        relay.hear();
                        Err(refused)
                    }
                    Err(ServiceError::TransportClosed) => {
                        let mut state = relay.state.subscribe();
                        let left = state.wait_for(|held| held.started() != Some(uplink.start)).await;
                        match left.as_deref().map(|held| &held.server) {
                            Ok(Server::Down { cause } | Server::Idle { cause: Some(cause) }) => Err(ToolError(ProxyError::Unavailable { outage, cause: cause.clone() }).into()),
                            Ok(Server::Idle { cause: None } | Server::Starting | Server::Up { .. }) => Err(ToolError(ProxyError::Lost).into()),
                            Ok(Server::Stopped) | Err(watch::error::RecvError { .. }) => Err(McpError::Stopping.into()),
                        }
                    }
                    Err(error) => Err(refuse(error)),
                }
            }
            .boxed()
        }
        *incoming.get_meta_mut() = context.meta.clone();
        let target = match &incoming {
            ClientRequest::CallToolRequest(call) => Some(&*call.params.name),
            ClientRequest::GetPromptRequest(prompt) => Some(prompt.params.name.as_str()),
            ClientRequest::ReadResourceRequest(read) => Some(read.params.uri.as_str()),
            _ => None,
        };
        let caller = Arc::new(Caller { peer: context.peer.clone(), initialized: uses_legacy_lifecycle(&context), key: (incoming.method().to_owned(), target.map(str::to_owned)) });
        let admitted = self.reach(|held| {
            let uplink = held.serving().cloned()?;
            held.calls.push(caller.clone());
            Some(uplink)
        });
        let uplink = DropGuard::new(admitted.await?, |_| {
            self.state.send_modify(|held| {
                held.calls.retain(|call| !Arc::ptr_eq(call, &caller));
                held.touched = Instant::now();
            });
        });
        let progress = Progress::default();
        progress.relay(&context, exchanged(self, &caller, &uplink, &context, &progress, incoming, PACING.build())).await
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
        self.reach(|held| held.uplink.is_some().then_some(())).await?;
        context.peer.set_peer_info(request.clone());
        self.negotiate_initialize(&request)
    }

    async fn discover(&self, _: RequestContext<RoleServer>) -> Result<DiscoverResult, ErrorData> {
        self.reach(|held| held.uplink.is_some().then_some(())).await?;
        Ok(DiscoverResult::from_server_info(self.supported_protocol_versions().into_owned(), self.get_info()))
    }

    fn get_info(&self) -> ServerConfig {
        self.state.borrow().uplink.as_ref().map_or_default(|Uplink { info, .. }| {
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
