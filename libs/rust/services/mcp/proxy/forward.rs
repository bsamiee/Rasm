use core::hash::BuildHasher as _;
use core::mem::{self, DropGuard};
use core::pin::pin;
use core::time::Duration;
use std::error::Report;
use std::hash::RandomState;
use std::sync::Arc;

use backon::{BackoffBuilder as _, ExponentialBackoff, ExponentialBuilder};
use futures::{StreamExt as _, TryStreamExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResponse, CancelTaskParams, CancelTaskRequest, ClientRequest, CompleteRequest, CompleteRequestParams, CompleteResult, CustomRequest, CustomResult,
    DEFAULT_MRTR_MAX_ROUNDS, DiscoverResult, ErrorCode, GetMeta as _, GetPromptRequest, GetPromptRequestParams, GetPromptResponse, GetSkillRequest, GetSkillRequestParams, GetSkillResult,
    GetTaskParams, GetTaskRequest, GetTaskResult, InitializeRequestParams, InitializeResult, InputRequest, InputRequiredResult, InputResponses, ListPromptsRequest, ListPromptsResult,
    ListResourceTemplatesRequest, ListResourceTemplatesResult, ListResourcesRequest, ListResourcesResult, ListSkillsRequest, ListSkillsResult, ListToolsRequest, ListToolsResult,
    NotificationMetaObject, PaginatedRequestParams, ProgressNotificationParam, ReadResourceDirectoryRequest, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequest,
    ReadResourceRequestParams, ReadResourceResponse, RequestMetaObject, ServerConfig, ServerNotification, ServerRequest, ServerResult, SubscribeRequestParams, SubscriptionFilter, UpdateTaskParams,
    UpdateTaskRequest,
};
use rmcp::service::{PeerRequestOptions, RequestContext, SubscriptionEnd};
use rmcp::{ErrorData, Peer, RoleClient, RoleServer, ServerHandler, ServiceError};
use tokio::sync::{Notify, broadcast, mpsc, oneshot, watch};
use tokio::time::{self, Instant};
use tokio_stream::wrappers::ReceiverStream;
use tokio_util::sync::CancellationToken;

use super::{Caller, Policy, Served, Server, State};
use crate::error::internal;
use crate::shared::resynced;
use crate::{McpError, Subscribe, relayed};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct Forward {
    pub(super) policy: Policy,
    pub(super) state: watch::Sender<State>,
    pub(super) demand: Notify,
    pub(super) stopping: CancellationToken,
    pub(super) progress: ProgressDispatcher,
    pub(super) notifier: broadcast::Sender<ServerNotification>,
    pub(super) hasher: RandomState,
}

impl Forward {
    // --- [STATE]

    async fn ready(&self) -> Result<(), McpError> {
        let mut state = self.state.subscribe();
        loop {
            match &state.borrow_and_update().server {
                Server::Up { peer: _, replacing: _ } => return Ok(()),
                Server::Down { cause } => return Err(McpError::Down { cause: cause.clone(), sent: false }),
                Server::Stopped => return Err(McpError::Stopping),
                Server::Idle { cause: _ } => self.demand.notify_one(),
                Server::Starting => {}
            }
            state.changed().await.map_err(|watch::error::RecvError { .. }| McpError::Stopping)?;
        }
    }

    async fn known(&self) -> Result<(), McpError> {
        if self.state.borrow().info.is_some() {
            return Ok(());
        }
        self.ready().await
    }

    async fn admit(&self, caller: Caller) -> Result<DropGuard<Served, impl FnOnce(Served)>, McpError> {
        let caller = Arc::new(caller);
        let served = loop {
            self.ready().await?;
            let mut admitted = None;
            self.state.send_if_modified(|held| {
                admitted = held.admit(&caller);
                admitted.is_some()
            });
            if let Some(served) = admitted {
                break served;
            }
        };
        Ok(DropGuard::new(served, move |_| self.state.send_modify(|held| held.release(&caller))))
    }

    async fn refusal(&self, start: u32, sent: bool) -> McpError {
        let mut state = self.state.subscribe();
        let left = state.wait_for(|held| !held.serves(start)).await.map_err(|watch::error::RecvError { .. }| McpError::Stopping);
        let held = match left {
            Ok(held) => held,
            Err(stopping) => return stopping,
        };
        match &held.server {
            Server::Down { cause } | Server::Idle { cause: Some(cause) } => McpError::Down { cause: cause.clone(), sent },
            Server::Stopped => McpError::Stopping,
            Server::Idle { cause: None } | Server::Starting | Server::Up { peer: _, replacing: _ } => McpError::Lost,
        }
    }

    pub(super) fn hear(&self) {
        self.state.send_if_modified(|held| {
            held.heard = Instant::now();
            false
        });
    }

    // --- [FORWARDING]

    async fn forward(&self, mut request: ClientRequest, context: RequestContext<RoleServer>) -> Result<ServerResult, ErrorData> {
        const PACING: ExponentialBuilder = ExponentialBuilder::new().with_min_delay(Duration::from_millis(50)).with_max_delay(Duration::from_millis(250)).without_max_times();
        let asked = &context;
        let answered = async |resent: &mut ClientRequest, required: InputRequiredResult, pacing: &mut ExponentialBackoff| -> Result<(), ErrorData> {
            let InputRequiredResult { input_requests, request_state, .. } = required;
            let inputs = input_requests.unwrap_or_default();
            match (inputs.is_empty(), &request_state) {
                (true, None) => return Err(fault(ServiceError::UnexpectedResponse)),
                (true, Some(_)) => time::sleep(pacing.next().unwrap_or_default()).await,
                (false, _) => *pacing = PACING.build(),
            }
            let answers = stream::iter(inputs).then(async |(key, input)| {
                let server = match input {
                    InputRequest::CreateMessage(message) => ServerRequest::CreateMessageRequest(message),
                    InputRequest::Elicitation(elicitation) => ServerRequest::ElicitRequest(elicitation),
                    InputRequest::ListRoots(roots) => ServerRequest::ListRootsRequest(roots),
                    _ => return Err(fault(ServiceError::UnexpectedResponse)),
                };
                let answer = asked.peer.send_request(server).await.map_err(fault)?;
                serde_json::to_value(answer).map(|answer| (key, answer)).map_err(internal)
            });
            let responses = answers.try_collect::<InputResponses>().await?;
            let (input_responses, state) = match resent {
                ClientRequest::CallToolRequest(call) => (&mut call.params.input_responses, &mut call.params.request_state),
                ClientRequest::GetPromptRequest(get) => (&mut get.params.input_responses, &mut get.params.request_state),
                ClientRequest::ReadResourceRequest(read) => (&mut read.params.input_responses, &mut read.params.request_state),
                _ => return Err(fault(ServiceError::UnexpectedResponse)),
            };
            *input_responses = (!responses.is_empty()).then_some(responses);
            *state = request_state;
            Ok(())
        };
        *request.get_meta_mut() = context.meta.clone();
        let initialized = context.protocol_version().is_none_or(|version| version.has_initialize());
        let target = match &request {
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
        let key = self.hasher.hash_one((request.method(), target));
        let served = self.admit(Caller { peer: context.peer.clone(), initialized, key }).await?;
        let (reported, updates) = mpsc::channel(1);
        let rounds = async move {
            let mut pacing = PACING.build();
            for _round in 0..DEFAULT_MRTR_MAX_ROUNDS {
                match self.sent(&served, request.clone(), asked, &reported).await? {
                    ServerResult::InputRequiredResult(required) if initialized => answered(&mut request, required, &mut pacing).await?,
                    answer => return Ok(answer),
                }
            }
            Err(fault(ServiceError::InputRequiredRoundsExceeded { max_rounds: DEFAULT_MRTR_MAX_ROUNDS }))
        };
        relayed(&context, ReceiverStream::new(updates), Box::pin(rounds)).await
    }

    async fn sent(&self, served: &Served, request: ClientRequest, context: &RequestContext<RoleServer>, reported: &mpsc::Sender<ProgressNotificationParam>) -> Result<ServerResult, ErrorData> {
        const SILENCE: Duration = Duration::from_secs(30);
        let stated = context.client_info().zip(context.client_capabilities());
        let options = stated.map_or_else(PeerRequestOptions::no_options, |(client, capabilities)| {
            PeerRequestOptions::no_options().with_meta(RequestMetaObject::with_client_context(served.info.protocol_version.clone(), client, capabilities))
        });
        let mut handle = match served.peer.send_cancellable_request(request, options).await {
            Ok(handle) => handle,
            Err(ServiceError::TransportClosed) => return Err(self.refusal(served.start, false).await.into()),
            Err(error) => return Err(fault(error)),
        };
        let token = handle.progress_token.clone();
        let updates = self.progress.subscribe(token.clone()).await;
        let silent = stream::once(async move {
            time::sleep(SILENCE).await;
            ProgressNotificationParam::new(token, 0.0)
        });
        let mut reports = pin!(stream::select(updates, silent));
        let received = loop {
            tokio::select! {
                biased;
                Some(report) = reports.next() => {
                    let (Ok(()) | Err(mpsc::error::SendError(_))) = reported.send(report).await;
                }
                received = &mut handle.rx => break received,
                () = context.ct.cancelled() => return handle.cancel(None).await.map_err(fault).and(Err(fault(ServiceError::Cancelled { reason: None }))),
            }
        };
        match received {
            Ok(Ok(answer)) => {
                self.state.send_if_modified(|held| {
                    held.heard = Instant::now();
                    mem::take(&mut held.failures) > 0
                });
                Ok(answer)
            }
            Ok(Err(ServiceError::McpError(refused))) => {
                self.hear();
                Err(refused)
            }
            Ok(Err(ServiceError::TransportClosed)) | Err(oneshot::error::RecvError { .. }) => Err(self.refusal(served.start, true).await.into()),
            Ok(Err(error)) => Err(fault(error)),
        }
    }
}

macro_rules! forwarded {
    (@new $request:ident, $params:ident) => { $request::new($params) };
    (@optional $request:ident, $params:ident) => { $request { params: $params, ..Default::default() } };
    ($($method:ident($params:ty) $form:ident $request:ident -> $result:ty { $($variant:ident),+ };)*) => {$(
        async fn $method(&self, request: $params, context: RequestContext<RoleServer>) -> Result<$result, ErrorData> {
            match self.forward(ClientRequest::$request(forwarded!(@$form $request, request)), context).await? {
                $(ServerResult::$variant(result) => Ok(result.into()),)+
                _ => Err(fault(ServiceError::UnexpectedResponse)),
            }
        }
    )*};
}

impl ServerHandler for Forward {
    forwarded! {
        complete(CompleteRequestParams) new CompleteRequest -> CompleteResult { CompleteResult };
        get_prompt(GetPromptRequestParams) new GetPromptRequest -> GetPromptResponse { GetPromptResult, InputRequiredResult };
        list_prompts(Option<PaginatedRequestParams>) optional ListPromptsRequest -> ListPromptsResult { ListPromptsResult };
        list_resources(Option<PaginatedRequestParams>) optional ListResourcesRequest -> ListResourcesResult { ListResourcesResult };
        list_resource_templates(Option<PaginatedRequestParams>) optional ListResourceTemplatesRequest -> ListResourceTemplatesResult { ListResourceTemplatesResult };
        read_resource(ReadResourceRequestParams) new ReadResourceRequest -> ReadResourceResponse { ReadResourceResult, InputRequiredResult };
        call_tool(CallToolRequestParams) new CallToolRequest -> CallToolResponse { CallToolResult, CreateTaskResult, InputRequiredResult };
        list_tools(Option<PaginatedRequestParams>) optional ListToolsRequest -> ListToolsResult { ListToolsResult };
        get_task(GetTaskParams) new GetTaskRequest -> GetTaskResult { GetTaskResult };
        list_skills(Option<PaginatedRequestParams>) optional ListSkillsRequest -> ListSkillsResult { ListSkillsResult };
        get_skill(GetSkillRequestParams) new GetSkillRequest -> GetSkillResult { GetSkillResult };
        read_resource_directory(ReadResourceDirectoryRequestParams) new ReadResourceDirectoryRequest -> ReadResourceDirectoryResult { ListResourcesResult };
    }

    async fn update_task(&self, request: UpdateTaskParams, context: RequestContext<RoleServer>) -> Result<(), ErrorData> {
        acknowledged(&self.forward(ClientRequest::UpdateTaskRequest(UpdateTaskRequest::new(request)), context).await?)
    }

    async fn cancel_task(&self, request: CancelTaskParams, context: RequestContext<RoleServer>) -> Result<(), ErrorData> {
        acknowledged(&self.forward(ClientRequest::CancelTaskRequest(CancelTaskRequest::new(request)), context).await?)
    }

    async fn on_custom_request(&self, request: CustomRequest, context: RequestContext<RoleServer>) -> Result<CustomResult, ErrorData> {
        match self.forward(ClientRequest::CustomRequest(request), context).await? {
            ServerResult::CustomResult(result) => Ok(result),
            _ => Err(fault(ServiceError::UnexpectedResponse)),
        }
    }

    async fn initialize(&self, request: InitializeRequestParams, context: RequestContext<RoleServer>) -> Result<InitializeResult, ErrorData> {
        self.known().await?;
        context.peer.set_peer_info(request.clone());
        self.negotiate_initialize(&request)
    }

    async fn discover(&self, _: RequestContext<RoleServer>) -> Result<DiscoverResult, ErrorData> {
        self.known().await?;
        Ok(DiscoverResult::from_server_info(self.supported_protocol_versions().into_owned(), self.get_info()))
    }

    fn get_info(&self) -> ServerConfig {
        self.state.borrow().info.as_deref().map_or_else(ServerConfig::default, |info| {
            let mut capabilities = info.capabilities.clone();
            capabilities.logging = None;
            let mut config = info.server_info.clone().into_iter().fold(ServerConfig::new(capabilities), ServerConfig::with_server_info);
            config.instructions.clone_from(&info.instructions);
            config.meta.clone_from(&info.meta);
            config
        })
    }
}

impl Subscribe for Forward {
    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError> { Ok(subscribed(self.state.subscribe(), self.notifier.clone(), uri.to_owned())) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn fault(error: ServiceError) -> ErrorData {
    match error {
        ServiceError::McpError(data) => data,
        other => internal(other),
    }
}

fn acknowledged(result: &ServerResult) -> Result<(), ErrorData> {
    match result {
        ServerResult::TaskAckResult(_) | ServerResult::EmptyResult(_) => Ok(()),
        _ => Err(fault(ServiceError::UnexpectedResponse)),
    }
}

#[expect(deprecated, reason = "servers opened with initialize take resources/subscribe, which rmcp deprecates for subscriptions/listen")]
async fn subscribed(mut state: watch::Receiver<State>, notifier: broadcast::Sender<ServerNotification>, uri: String) {
    let linked = async |receiver: &mut watch::Receiver<State>| {
        let reached = receiver.wait_for(|held| match held.server {
            Server::Up { peer: _, replacing: _ } | Server::Stopped => true,
            Server::Idle { cause: _ } | Server::Starting | Server::Down { cause: _ } => false,
        });
        match reached.await {
            Ok(held) => held.served(),
            Err(watch::error::RecvError { .. }) => None,
        }
    };
    while let Some(Served { peer, info: _, start }) = linked(&mut state).await {
        let filter = SubscriptionFilter::builder().resource_subscription(&uri).build();
        let kept = match followed(&peer, &notifier, filter).await {
            Err(ServiceError::McpError(refused)) if refused.code == ErrorCode::METHOD_NOT_FOUND => peer.subscribe(SubscribeRequestParams::new(&uri)).await,
            listened => listened,
        };
        if let Err(error) = kept {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), uri, "server subscription failed");
        }
        if let Err(watch::error::RecvError { .. }) = state.wait_for(|held| !held.serves(start)).await {
            break;
        }
    }
}

pub(super) async fn followed(peer: &Peer<RoleClient>, notifier: &broadcast::Sender<ServerNotification>, filter: SubscriptionFilter) -> Result<(), ServiceError> {
    let fanned = |mut notification: ServerNotification| {
        *notification.get_meta_mut() = NotificationMetaObject::default();
        let (Ok(_) | Err(broadcast::error::SendError(_))) = notifier.send(notification);
    };
    let mut subscription = peer.listen(filter).await?;
    loop {
        match (subscription.next().await?, subscription.end()) {
            (Some(notification), _) => fanned(notification),
            (None, Some(SubscriptionEnd::Lagged { capacity: _ })) => {
                subscription = peer.listen(subscription.acknowledged().clone()).await?;
                let acknowledged = subscription.acknowledged();
                resynced(acknowledged, acknowledged.resource_subscriptions.iter().flatten().cloned()).for_each(&fanned);
            }
            (None, end) => {
                tracing::debug!(?end, "server subscription ended");
                return Ok(());
            }
        }
    }
}
