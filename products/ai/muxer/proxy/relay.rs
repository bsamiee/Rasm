use core::future::pending;
use core::mem::{self, DropGuard};
use core::time::Duration;
use std::error::Report;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use backon::{BackoffBuilder as _, ExponentialBuilder};
use futures::future::OptionFuture;
use futures::stream::FuturesUnordered;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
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
            match (taken, &self.state.borrow().server) {
                (Some(taken), _) => return Ok(taken),
                (None, Server::Down { cause }) => return Err(ToolError(ProxyError::Down { cause: cause.clone(), sent: false }).into()),
                (None, Server::Stopped) => return Err(McpError::Stopping.into()),
                (None, Server::Idle { .. }) => self.demand.notify_one(),
                (None, Server::Starting | Server::Up { .. }) => {}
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
        let notifier = self.notifier.clone();
        let uplinks = stream::unfold((self.state.subscribe(), None), async |(mut state, kept)| {
            let served = state.wait_for(|held| held.serving().is_some_and(|uplink| Some(uplink.start) != kept)).await;
            let uplink = served.map_or_else(|watch::error::RecvError { .. }| None, |held| held.serving().cloned())?;
            let start = uplink.start;
            Some((uplink, (state, Some(start))))
        });
        async move {
            let followed = uplinks.then(async |uplink| uplink.follow(&notifier, &filter).await);
            followed.for_each(async |ended| ended.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server subscription failed"))).await;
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
            let (ClientRequest::CallToolRequest(CallToolRequest { params: CallToolRequestParams { input_responses, request_state, .. }, .. })
            | ClientRequest::GetPromptRequest(GetPromptRequest { params: GetPromptRequestParams { input_responses, request_state, .. }, .. })
            | ClientRequest::ReadResourceRequest(ReadResourceRequest { params: ReadResourceRequestParams { input_responses, request_state, .. }, .. })) = &mut request
            else {
                return Err(refuse(ServiceError::UnexpectedResponse));
            };
            let inputs = required.input_requests.unwrap_or_default();
            OptionFuture::from(inputs.is_empty().then(|| time::sleep(pause))).await;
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
        let meta = stated.map(|(client, capabilities)| RequestMetaObject::with_client_context(uplink.info.protocol_version.clone(), client, capabilities));
        let options = meta.into_iter().fold(PeerRequestOptions::no_options(), PeerRequestOptions::with_meta);
        let opened = uplink.peer.send_cancellable_request(request, options).await;
        let sent = opened.is_ok();
        let received = try bikeshed Result<ServerResult, ServiceError> {
            let mut handle = opened?;
            let updates = self.progress.subscribe(handle.progress_token.clone()).await.map(|update| (update.progress, update.total, update.message));
            let silent = stream::once(time::sleep(SILENCE)).map(|()| (0.0, None, None));
            let reported = stream::select(updates, silent).for_each(async |(value, total, message)| progress.report(value, total, message));
            tokio::select! {
                biased;
                unending = reported.then(|()| pending()) => unending,
                received = &mut handle.rx => received.map_err(|oneshot::error::RecvError { .. }| ServiceError::TransportClosed).flatten(),
                () = context.ct.cancelled() => handle.cancel(None).await.and(Err(ServiceError::Cancelled { reason: None })),
            }?
        };
        match received {
            Ok(mut answer) => {
                self.state.send_if_modified(|held| {
                    held.heard = Instant::now();
                    mem::take(&mut held.failures) > 0
                });
                if uplink.info.protocol_version.has_initialize()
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
