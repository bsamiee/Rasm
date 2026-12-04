use core::mem::{self, DropGuard};
use core::pin::pin;
use core::time::Duration;
use std::error::Report;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use backon::{BackoffBuilder as _, ExponentialBuilder};
use futures::stream::FuturesUnordered;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::{HubService, McpError, Progress, ToolError, fail, refuse, uses_legacy_lifecycle};
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResponse, CallToolResult, CancelTaskParams, CancelTaskRequest, ClientRequest, CompleteRequest, CompleteRequestParams, CompleteResult,
    CustomRequest, CustomResult, DEFAULT_MRTR_MAX_ROUNDS, DiscoverResult, GetMeta as _, GetPromptRequest, GetPromptRequestParams, GetPromptResponse, GetPromptResult, GetSkillRequest,
    GetSkillRequestParams, GetSkillResult, GetTaskParams, GetTaskRequest, GetTaskResult, InitializeRequestParams, InitializeResult, InputRequest, InputResponses, ListPromptsRequest,
    ListPromptsResult, ListResourceTemplatesRequest, ListResourceTemplatesResult, ListResourcesRequest, ListResourcesResult, ListSkillsRequest, ListSkillsResult, ListToolsRequest, ListToolsResult,
    PaginatedRequestParams, ReadResourceDirectoryRequest, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequest, ReadResourceRequestParams, ReadResourceResponse,
    ReadResourceResult, RequestMetaObject, ResultType, ServerConfig, ServerNotification, ServerRequest, ServerResult, SubscriptionFilter, UpdateTaskParams, UpdateTaskRequest,
};
use rmcp::service::{PeerRequestOptions, RequestContext};
use rmcp::{ErrorData, RoleServer, ServerHandler, ServiceError};
use tokio::sync::{Notify, broadcast, oneshot, watch};
use tokio::time::{self, Instant};

use super::{Caller, IdleTimeout, ProxyError, Server, State, Uplink};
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
        let mut state = self.state.subscribe();
        loop {
            let mut taken = None;
            self.state.send_if_modified(|held| {
                taken = take(held);
                taken.is_some()
            });
            if let Some(taken) = taken {
                return Ok(taken);
            }
            match &self.state.borrow().server {
                Server::Down { cause } => {
                    return Err(ToolError(ProxyError::Down { cause: cause.clone(), sent: false }).into());
                }
                Server::Stopped => return Err(McpError::Stopping.into()),
                Server::Idle { .. } => self.demand.notify_one(),
                Server::Starting | Server::Up { .. } => {}
            }
            state.changed().await.map_err(|watch::error::RecvError { .. }| McpError::Stopping)?;
        }
    }

    async fn diagnose(&self, start: u32, sent: bool) -> ErrorData {
        let mut state = self.state.subscribe();
        let left = state.wait_for(|held| held.serving().is_none_or(|uplink| uplink.start != start)).await;
        match left.as_deref().map(|held| &held.server) {
            Ok(Server::Down { cause } | Server::Idle { cause: Some(cause) }) => ToolError(ProxyError::Down { cause: cause.clone(), sent }).into(),
            Ok(Server::Idle { cause: None } | Server::Starting | Server::Up { .. }) => ToolError(ProxyError::Lost).into(),
            Ok(Server::Stopped) | Err(watch::error::RecvError { .. }) => McpError::Stopping.into(),
        }
    }

    pub(super) fn hear(&self) {
        self.state.send_if_modified(|held| {
            held.heard = Instant::now();
            false
        });
    }

    pub(super) fn follow(&self, filter: SubscriptionFilter) -> impl Future<Output = ()> + Send + 'static {
        let (mut state, notifier) = (self.state.subscribe(), self.notifier.clone());
        async move {
            let mut kept = None;
            while let Ok(Some(uplink)) = state.wait_for(|held| held.serving().is_some_and(|uplink| Some(uplink.start) != kept)).await.map(|held| held.serving().cloned()) {
                kept = Some(uplink.start);
                uplink.follow(&notifier, &filter).await.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server subscription failed"));
            }
        }
    }

    // --- [FORWARDING]

    async fn forward(&self, mut request: ClientRequest, context: RequestContext<RoleServer>) -> Result<ServerResult, ErrorData> {
        *request.get_meta_mut() = context.meta.clone();
        let target = match &request {
            ClientRequest::CallToolRequest(call) => Some(&*call.params.name),
            ClientRequest::GetPromptRequest(prompt) => Some(prompt.params.name.as_str()),
            ClientRequest::ReadResourceRequest(read) => Some(read.params.uri.as_str()),
            _ => None,
        };
        let key = (request.method().to_owned(), target.map(str::to_owned));
        let caller = Arc::new(Caller { peer: context.peer.clone(), initialized: uses_legacy_lifecycle(&context), key });
        let admitted = self.reach(|held| {
            let uplink = held.serving().cloned()?;
            held.calls.push(Arc::clone(&caller));
            Some(uplink)
        });
        let uplink = DropGuard::new(admitted.await?, |_| {
            self.state.send_modify(|held| {
                held.calls.retain(|call| !Arc::ptr_eq(call, &caller));
                held.touched = Instant::now();
            });
        });
        let progress = Progress::default();
        progress.relay(&context, self.rounds(&uplink, request, &context, &progress)).await
    }

    async fn rounds(&self, uplink: &Uplink, mut request: ClientRequest, context: &RequestContext<RoleServer>, progress: &Progress) -> Result<ServerResult, ErrorData> {
        const PACING: ExponentialBuilder = ExponentialBuilder::new().with_min_delay(Duration::from_millis(50)).with_max_delay(Duration::from_millis(250)).with_max_times(DEFAULT_MRTR_MAX_ROUNDS);
        for pause in PACING.build() {
            let required = match self.send(uplink, request.clone(), context, progress).await? {
                ServerResult::InputRequiredResult(required) if uses_legacy_lifecycle(context) => required,
                answered => return Ok(answered),
            };
            let (input_responses, request_state) = match &mut request {
                ClientRequest::CallToolRequest(call) => (&mut call.params.input_responses, &mut call.params.request_state),
                ClientRequest::GetPromptRequest(prompt) => (&mut prompt.params.input_responses, &mut prompt.params.request_state),
                ClientRequest::ReadResourceRequest(read) => (&mut read.params.input_responses, &mut read.params.request_state),
                _ => return Err(refuse(ServiceError::UnexpectedResponse)),
            };
            let inputs = required.input_requests.unwrap_or_default();
            if inputs.is_empty() {
                time::sleep(pause).await;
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
            *request_state = required.request_state;
        }
        Err(refuse(ServiceError::InputRequiredRoundsExceeded { max_rounds: DEFAULT_MRTR_MAX_ROUNDS }))
    }

    async fn send(&self, uplink: &Uplink, request: ClientRequest, context: &RequestContext<RoleServer>, progress: &Progress) -> Result<ServerResult, ErrorData> {
        const SILENCE: Duration = Duration::from_secs(30);
        let stated = context.client_info().zip(context.client_capabilities());
        let options = stated.map_or_else(PeerRequestOptions::no_options, |(client, capabilities)| {
            PeerRequestOptions::no_options().with_meta(RequestMetaObject::with_client_context(uplink.info.protocol_version.clone(), client, capabilities))
        });
        let mut sent = false;
        let received = try bikeshed Result<ServerResult, ServiceError> {
            let mut handle = uplink.peer.send_cancellable_request(request, options).await?;
            sent = true;
            let updates = self.progress.subscribe(handle.progress_token.clone()).await.map(|update| (update.progress, update.total, update.message));
            let silent = stream::once(time::sleep(SILENCE)).map(|()| (0.0, None, None));
            let mut reports = pin!(stream::select(updates, silent));
            loop {
                tokio::select! {
                    biased;
                    Some((value, total, message)) = reports.next() => progress.report(value, total, message),
                    received = &mut handle.rx => break received.map_err(|oneshot::error::RecvError { .. }| ServiceError::TransportClosed).flatten()?,
                    () = context.ct.cancelled() => break handle.cancel(None).await.and(Err(ServiceError::Cancelled { reason: None }))?,
                }
            }
        };
        match received {
            Ok(mut answer) => {
                self.state.send_if_modified(|held| {
                    held.heard = Instant::now();
                    mem::take(&mut held.failures) > 0
                });
                if uplink.info.protocol_version.has_initialize()
                    && !uses_legacy_lifecycle(context)
                    && let ServerResult::CallToolResult(CallToolResult { result_type, .. })
                    | ServerResult::CompleteResult(CompleteResult { result_type, .. })
                    | ServerResult::GetPromptResult(GetPromptResult { result_type, .. })
                    | ServerResult::GetSkillResult(GetSkillResult { result_type, .. })
                    | ServerResult::ListPromptsResult(ListPromptsResult { result_type, .. })
                    | ServerResult::ListResourceTemplatesResult(ListResourceTemplatesResult { result_type, .. })
                    | ServerResult::ListResourcesResult(ListResourcesResult { result_type, .. })
                    | ServerResult::ListSkillsResult(ListSkillsResult { result_type, .. })
                    | ServerResult::ListToolsResult(ListToolsResult { result_type, .. })
                    | ServerResult::ReadResourceResult(ReadResourceResult { result_type, .. }) = &mut answer
                {
                    result_type.get_or_insert(ResultType::COMPLETE);
                }
                Ok(answer)
            }
            Err(ServiceError::McpError(refused)) => {
                self.hear();
                Err(refused)
            }
            Err(ServiceError::TransportClosed) => Err(self.diagnose(uplink.start, sent).await),
            Err(error) => Err(refuse(error)),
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
        self.reach(|held| held.uplink.is_some().then_some(())).await?;
        context.peer.set_peer_info(request.clone());
        self.negotiate_initialize(&request)
    }

    async fn discover(&self, _: RequestContext<RoleServer>) -> Result<DiscoverResult, ErrorData> {
        self.reach(|held| held.uplink.is_some().then_some(())).await?;
        Ok(DiscoverResult::from_server_info(self.supported_protocol_versions().into_owned(), self.get_info()))
    }

    fn get_info(&self) -> ServerConfig {
        let held = self.state.borrow();
        let Some(Uplink { info, .. }) = &held.uplink else {
            return ServerConfig::default();
        };
        let mut capabilities = info.capabilities.clone();
        capabilities.logging = None;
        let server = info.server_info.clone().unwrap_or_else(|| rasm_mcp::implementation!());
        let mut config = ServerConfig::new(capabilities).with_server_info(server);
        config.instructions.clone_from(&info.instructions);
        config.meta.clone_from(&info.meta);
        config
    }
}

impl HubService for Relay {
    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError> { Ok(self.follow(SubscriptionFilter::builder().resource_subscription(uri).build())) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn acknowledge(result: &ServerResult) -> Result<(), ErrorData> {
    match result {
        ServerResult::TaskAckResult(_) | ServerResult::EmptyResult(_) => Ok(()),
        _ => Err(refuse(ServiceError::UnexpectedResponse)),
    }
}
