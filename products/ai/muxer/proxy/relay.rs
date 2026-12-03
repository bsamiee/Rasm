use core::error::Error;
use core::hash::BuildHasher as _;
use core::mem::{self, DropGuard};
use core::pin::pin;
use core::time::Duration;
use std::error::Report;
use std::hash::RandomState;
use std::sync::Arc;

use backon::{BackoffBuilder as _, ExponentialBackoff, ExponentialBuilder};
use futures::stream::FuturesUnordered;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::{HubService, McpError, Progress, ToolError, resync, uses_legacy_lifecycle};
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResponse, CancelTaskParams, CancelTaskRequest, ClientRequest, CompleteRequest, CompleteRequestParams, CompleteResult, CustomRequest, CustomResult,
    DEFAULT_MRTR_MAX_ROUNDS, DiscoverResult, GetMeta as _, GetPromptRequest, GetPromptRequestParams, GetPromptResponse, GetSkillRequest, GetSkillRequestParams, GetSkillResult, GetTaskParams,
    GetTaskRequest, GetTaskResult, InitializeRequestParams, InitializeResult, InputRequest, InputRequiredResult, InputResponses, ListPromptsRequest, ListPromptsResult, ListResourceTemplatesRequest,
    ListResourceTemplatesResult, ListResourcesRequest, ListResourcesResult, ListSkillsRequest, ListSkillsResult, ListToolsRequest, ListToolsResult, NotificationMetaObject, PaginatedRequestParams,
    ReadResourceDirectoryRequest, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequest, ReadResourceRequestParams, ReadResourceResponse, RequestMetaObject, ServerConfig,
    ServerNotification, ServerRequest, ServerResult, SubscriptionFilter, UpdateTaskParams, UpdateTaskRequest,
};
use rmcp::service::{PeerRequestOptions, RequestContext, SubscriptionEnd};
use rmcp::{ErrorData, Peer, RoleClient, RoleServer, ServerHandler, ServiceError};
use tokio::sync::{Notify, broadcast, oneshot, watch};
use tokio::time::{self, Instant};
use tokio_util::sync::CancellationToken;

use super::{Caller, Policy, ProxyError, Server, State, Uplink};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Relay {
    pub(super) policy: Policy,
    pub(super) state: watch::Sender<State>,
    pub(super) demand: Notify,
    pub(super) stopping: CancellationToken,
    pub(super) progress: ProgressDispatcher,
    pub(super) notifier: broadcast::Sender<ServerNotification>,
    pub(super) hasher: RandomState,
}

impl Relay {
    // --- [STATE]

    async fn reach(&self) -> Result<(), ErrorData> {
        let mut state = self.state.subscribe();
        loop {
            match &state.borrow_and_update().server {
                Server::Up { peer: _, replacing: _ } => return Ok(()),
                Server::Down { cause } => return Err(ToolError(ProxyError::Down { cause: cause.clone(), sent: false }).into()),
                Server::Stopped => return Err(McpError::Stopping.into()),
                Server::Idle { cause: _ } => self.demand.notify_one(),
                Server::Starting => {}
            }
            state.changed().await.map_err(|watch::error::RecvError { .. }| McpError::Stopping)?;
        }
    }

    async fn identify(&self) -> Result<(), ErrorData> {
        if self.state.borrow().info.is_some() {
            return Ok(());
        }
        self.reach().await
    }

    async fn admit(&self, caller: Caller) -> Result<DropGuard<Uplink, impl FnOnce(Uplink)>, ErrorData> {
        let caller = Arc::new(caller);
        let uplink = loop {
            self.reach().await?;
            let mut admitted = None;
            self.state.send_if_modified(|held| {
                admitted = held.admit(&caller);
                admitted.is_some()
            });
            if let Some(uplink) = admitted {
                break uplink;
            }
        };
        Ok(DropGuard::new(uplink, move |_| self.state.send_modify(|held| held.release(&caller))))
    }

    async fn diagnose(&self, start: u32, sent: bool) -> ErrorData {
        let mut state = self.state.subscribe();
        let left = state.wait_for(|held| !held.serves(start)).await;
        match left.as_deref().map(|held| &held.server) {
            Ok(Server::Down { cause } | Server::Idle { cause: Some(cause) }) => ToolError(ProxyError::Down { cause: cause.clone(), sent }).into(),
            Ok(Server::Idle { cause: None } | Server::Starting | Server::Up { peer: _, replacing: _ }) => ToolError(ProxyError::Lost).into(),
            Ok(Server::Stopped) | Err(watch::error::RecvError { .. }) => McpError::Stopping.into(),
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
        *request.get_meta_mut() = context.meta.clone();
        let initialized = uses_legacy_lifecycle(&context);
        let target = match &request {
            ClientRequest::CallToolRequest(call) => Some(&*call.params.name),
            ClientRequest::GetPromptRequest(prompt) => Some(prompt.params.name.as_str()),
            ClientRequest::ReadResourceRequest(read) => Some(read.params.uri.as_str()),
            _ => None,
        };
        let key = self.hasher.hash_one((request.method(), target));
        let uplink = self.admit(Caller { peer: context.peer.clone(), initialized, key }).await?;
        let answer = async |resent: &mut ClientRequest, required: InputRequiredResult, pacing: &mut ExponentialBackoff| -> Result<(), ErrorData> {
            let (input_responses, state) = match resent {
                ClientRequest::CallToolRequest(call) => (&mut call.params.input_responses, &mut call.params.request_state),
                ClientRequest::GetPromptRequest(prompt) => (&mut prompt.params.input_responses, &mut prompt.params.request_state),
                ClientRequest::ReadResourceRequest(read) => (&mut read.params.input_responses, &mut read.params.request_state),
                _ => return Err(refuse(ServiceError::UnexpectedResponse)),
            };
            let InputRequiredResult { input_requests, request_state, .. } = required;
            let inputs = input_requests.unwrap_or_default();
            match (inputs.is_empty(), &request_state) {
                (true, None) => return Err(refuse(ServiceError::UnexpectedResponse)),
                (true, Some(_)) => time::sleep(pacing.next().unwrap_or_default()).await,
                (false, _) => *pacing = PACING.build(),
            }
            let answers = inputs.into_iter().map(async |(name, input)| {
                let asked = match input {
                    InputRequest::CreateMessage(message) => ServerRequest::CreateMessageRequest(message),
                    InputRequest::Elicitation(elicitation) => ServerRequest::ElicitRequest(elicitation),
                    InputRequest::ListRoots(roots) => ServerRequest::ListRootsRequest(roots),
                    _ => return Err(refuse(ServiceError::UnexpectedResponse)),
                };
                let answered = context.peer.send_request(asked).await.map_err(refuse)?;
                serde_json::to_value(answered).map(|answered| (name, answered)).map_err(fail)
            });
            let responses = answers.collect::<FuturesUnordered<_>>().try_collect::<InputResponses>().await?;
            *input_responses = (!responses.is_empty()).then_some(responses);
            *state = request_state;
            Ok(())
        };
        let progress = Progress::default();
        let rounds = async {
            let mut pacing = PACING.build();
            for _round in 0..DEFAULT_MRTR_MAX_ROUNDS {
                match self.send(&uplink, request.clone(), &context, &progress).await? {
                    ServerResult::InputRequiredResult(required) if initialized => answer(&mut request, required, &mut pacing).await?,
                    answered => return Ok(answered),
                }
            }
            Err(refuse(ServiceError::InputRequiredRoundsExceeded { max_rounds: DEFAULT_MRTR_MAX_ROUNDS }))
        };
        progress.relay(&context, rounds).await
    }

    async fn send(&self, uplink: &Uplink, request: ClientRequest, context: &RequestContext<RoleServer>, progress: &Progress) -> Result<ServerResult, ErrorData> {
        let stated = context.client_info().zip(context.client_capabilities());
        let options = stated.map_or_else(PeerRequestOptions::no_options, |(client, capabilities)| {
            PeerRequestOptions::no_options().with_meta(RequestMetaObject::with_client_context(uplink.info.protocol_version.clone(), client, capabilities))
        });
        let mut handle = match uplink.peer.send_cancellable_request(request, options).await {
            Ok(handle) => handle,
            Err(ServiceError::TransportClosed) => return Err(self.diagnose(uplink.start, false).await),
            Err(error) => return Err(refuse(error)),
        };
        let updates = self.progress.subscribe(handle.progress_token.clone()).await.map(|update| (update.progress, update.total, update.message));
        let silent = stream::once(time::sleep(self.policy.silence)).map(|()| (0.0, None, None));
        let mut reports = pin!(stream::select(updates, silent));
        let received = loop {
            tokio::select! {
                biased;
                Some((value, total, message)) = reports.next() => progress.report(value, total, message),
                received = &mut handle.rx => break received,
                () = context.ct.cancelled() => return handle.cancel(None).await.map_err(refuse).and(Err(refuse(ServiceError::Cancelled { reason: None }))),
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
            Ok(Err(ServiceError::TransportClosed)) | Err(oneshot::error::RecvError { .. }) => Err(self.diagnose(uplink.start, true).await),
            Ok(Err(error)) => Err(refuse(error)),
        }
    }
}

macro_rules! forward {
    (@new $request:ident, $params:ident) => { $request::new($params) };
    (@optional $request:ident, $params:ident) => { $request { params: $params, ..Default::default() } };
    (@whole $request:ident, $params:ident) => { $params };
    ($($method:ident($params:ty) $form:ident $request:ident -> $result:ty { $($variant:ident),+ };)*) => {$(
        async fn $method(&self, request: $params, context: RequestContext<RoleServer>) -> Result<$result, ErrorData> {
            match self.forward(ClientRequest::$request(forward!(@$form $request, request)), context).await? {
                $(ServerResult::$variant(result) => Ok(result.into()),)+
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
        list_skills(Option<PaginatedRequestParams>) optional ListSkillsRequest -> ListSkillsResult { ListSkillsResult };
        get_skill(GetSkillRequestParams) new GetSkillRequest -> GetSkillResult { GetSkillResult };
        read_resource_directory(ReadResourceDirectoryRequestParams) new ReadResourceDirectoryRequest -> ReadResourceDirectoryResult { ListResourcesResult };
        on_custom_request(CustomRequest) whole CustomRequest -> CustomResult { CustomResult };
    }

    async fn update_task(&self, request: UpdateTaskParams, context: RequestContext<RoleServer>) -> Result<(), ErrorData> {
        acknowledge(&self.forward(ClientRequest::UpdateTaskRequest(UpdateTaskRequest::new(request)), context).await?)
    }

    async fn cancel_task(&self, request: CancelTaskParams, context: RequestContext<RoleServer>) -> Result<(), ErrorData> {
        acknowledge(&self.forward(ClientRequest::CancelTaskRequest(CancelTaskRequest::new(request)), context).await?)
    }

    async fn initialize(&self, request: InitializeRequestParams, context: RequestContext<RoleServer>) -> Result<InitializeResult, ErrorData> {
        self.identify().await?;
        context.peer.set_peer_info(request.clone());
        self.negotiate_initialize(&request)
    }

    async fn discover(&self, _: RequestContext<RoleServer>) -> Result<DiscoverResult, ErrorData> {
        self.identify().await?;
        Ok(DiscoverResult::from_server_info(self.supported_protocol_versions().into_owned(), self.get_info()))
    }

    fn get_info(&self) -> ServerConfig {
        let held = self.state.borrow();
        let Some(info) = &held.info else { return ServerConfig::default() };
        let mut capabilities = info.capabilities.clone();
        capabilities.logging = None;
        let server = info.server_info.clone().unwrap_or_else(|| self.policy.client.clone());
        let mut config = ServerConfig::new(capabilities).with_server_info(server);
        config.instructions.clone_from(&info.instructions);
        config.meta.clone_from(&info.meta);
        config
    }
}

impl HubService for Relay {
    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError> {
        let mut state = self.state.subscribe();
        let notifier = self.notifier.clone();
        let uri = uri.to_owned();
        Ok(async move {
            let mut kept = None;
            while let Ok(Some(uplink)) = state.wait_for(|held| held.uplink().is_some_and(|uplink| Some(uplink.start) != kept)).await.map(|held| held.uplink()) {
                kept = Some(uplink.start);
                uplink.watch(&uri, &notifier).await.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), uri, "server subscription failed"));
            }
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn refuse(error: ServiceError) -> ErrorData {
    match error {
        ServiceError::McpError(data) => data,
        other => fail(other),
    }
}

fn fail(error: impl Error) -> ErrorData { ErrorData::internal_error(Report::new(error).to_string(), None) }

fn acknowledge(result: &ServerResult) -> Result<(), ErrorData> {
    match result {
        ServerResult::TaskAckResult(_) | ServerResult::EmptyResult(_) => Ok(()),
        _ => Err(refuse(ServiceError::UnexpectedResponse)),
    }
}

pub(super) async fn follow(peer: &Peer<RoleClient>, notifier: &broadcast::Sender<ServerNotification>, filter: SubscriptionFilter) -> Result<(), ServiceError> {
    let fan = |mut notification: ServerNotification| {
        *notification.get_meta_mut() = NotificationMetaObject::default();
        let (Ok(_) | Err(broadcast::error::SendError(_))) = notifier.send(notification);
    };
    let mut subscription = peer.listen(filter).await?;
    loop {
        match (subscription.next().await?, subscription.end()) {
            (Some(notification), _) => fan(notification),
            (None, Some(SubscriptionEnd::Lagged { capacity: _ })) => {
                subscription = peer.listen(subscription.acknowledged().clone()).await?;
                let acknowledged = subscription.acknowledged();
                resync(acknowledged, acknowledged.resource_subscriptions.iter().flatten().cloned()).for_each(&fan);
            }
            (None, end) => {
                tracing::debug!(?end, "server subscription ended");
                return Ok(());
            }
        }
    }
}
