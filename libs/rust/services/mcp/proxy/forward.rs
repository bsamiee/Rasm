use core::pin::pin;
use core::time::Duration;
use std::borrow::Cow;
use std::error::Report;
use std::sync::Arc;

use futures::{StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResponse, CancelTaskParams, CancelTaskRequest, ClientRequest, CompleteRequest, CompleteRequestParams, CompleteResult, CustomRequest, CustomResult,
    DEFAULT_MRTR_MAX_ROUNDS, DiscoverResult, GetMeta as _, GetPromptRequest, GetPromptRequestParams, GetPromptResponse, GetSkillRequest, GetSkillRequestParams, GetSkillResult, GetTaskParams,
    GetTaskRequest, GetTaskResult, InitializeRequestParams, InitializeResult, InputRequest, InputRequiredResult, InputResponses, ListPromptsRequest, ListPromptsResult, ListResourceTemplatesRequest,
    ListResourceTemplatesResult, ListResourcesRequest, ListResourcesResult, ListSkillsRequest, ListSkillsResult, ListToolsRequest, ListToolsResult, NotificationMetaObject, PaginatedRequestParams,
    ProgressNotificationParam, ProtocolVersion, ReadResourceDirectoryRequest, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequest, ReadResourceRequestParams,
    ReadResourceResponse, RequestMetaObject, ServerConfig, ServerNotification, ServerRequest, ServerResult, SubscribeRequest, SubscribeRequestParams, SubscriptionFilter, UpdateTaskParams,
    UpdateTaskRequest,
};
use rmcp::service::{PeerRequestOptions, RequestContext, SubscriptionEnd};
use rmcp::{ErrorData, Peer, RoleClient, RoleServer, ServerHandler, ServiceError};
use tokio::sync::{broadcast, mpsc, oneshot};
use tokio::time;
use tokio_stream::wrappers::ReceiverStream;

use super::{Caller, Inner, Key, Reach, Served};
use crate::error::internal;
use crate::shared::resynced;
use crate::{McpError, Subscribe, relayed};

// --- [CONSTANTS] -----------------------------------------------------------------------

const SILENCE: Duration = Duration::from_secs(30);

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct Forward {
    inner: Arc<Inner>,
    notifier: broadcast::Sender<ServerNotification>,
}

impl Forward {
    pub(super) const fn new(inner: Arc<Inner>, notifier: broadcast::Sender<ServerNotification>) -> Self { Self { inner, notifier } }

    pub(super) fn notifier(&self) -> broadcast::Sender<ServerNotification> { self.notifier.clone() }

    async fn forward(&self, mut request: ClientRequest, context: RequestContext<RoleServer>) -> Result<ServerResult, ErrorData> {
        *request.get_meta_mut() = context.meta.clone();
        let served = self.inner.ready().await?;
        let initialized = context.protocol_version().is_none_or(|version| version.has_initialize());
        let _held = self.inner.begin(Caller { peer: context.peer.clone(), initialized, key: Key::from(&request) });
        let ((reported, updates), asked) = (mpsc::channel(1), &context);
        let rounds = async move {
            for _round in 0..DEFAULT_MRTR_MAX_ROUNDS {
                match self.sent(&served, request.clone(), asked, &reported).await? {
                    ServerResult::InputRequiredResult(required) if initialized => answered(&mut request, required, asked).await?,
                    answer => return Ok(answer),
                }
            }
            Err(fault(ServiceError::InputRequiredRoundsExceeded { max_rounds: DEFAULT_MRTR_MAX_ROUNDS }))
        };
        relayed(&context, ReceiverStream::new(updates), Box::pin(rounds)).await
    }

    async fn sent(&self, served: &Served, request: ClientRequest, context: &RequestContext<RoleServer>, reported: &mpsc::Sender<ProgressNotificationParam>) -> Result<ServerResult, ErrorData> {
        let stated = context.client_info().zip(context.client_capabilities()).filter(|_| !served.info.protocol_version.has_initialize());
        let options = stated.into_iter().fold(PeerRequestOptions::no_options(), |options, (client, capabilities)| {
            options.with_meta(RequestMetaObject::with_client_context(served.info.protocol_version.clone(), client, capabilities))
        });
        let mut handle = served.peer.send_cancellable_request(request, options).await.map_err(fault)?;
        let mut updates = self.inner.progress.subscribe(handle.progress_token.clone()).await;
        let mut silent = pin!(time::sleep(SILENCE));
        loop {
            tokio::select! {
                biased;
                Some(update) = updates.next() => {
                    let (Ok(()) | Err(mpsc::error::SendError(_))) = reported.send(update).await;
                }
                () = &mut silent, if !silent.is_elapsed() => {
                    let (Ok(()) | Err(mpsc::error::SendError(_))) = reported.send(ProgressNotificationParam::new(handle.progress_token.clone(), 0.0)).await;
                }
                received = &mut handle.rx => break match received {
                    Ok(Ok(answer)) => {
                        self.inner.succeed();
                        Ok(answer)
                    }
                    Ok(Err(ServiceError::TransportClosed)) | Err(oneshot::error::RecvError { .. }) => Err(self.inner.refusal(&served.info).await.into()),
                    Ok(Err(error)) => Err(fault(error)),
                },
                () = context.ct.cancelled() => break handle.cancel(None).await.map_err(fault).and(Err(fault(ServiceError::Cancelled { reason: None }))),
            }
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
        self.inner.info().await?;
        context.peer.set_peer_info(request.clone());
        self.negotiate_initialize(&request)
    }

    async fn discover(&self, _: RequestContext<RoleServer>) -> Result<DiscoverResult, ErrorData> {
        self.inner.info().await?;
        Ok(DiscoverResult::from_server_info(self.supported_protocol_versions().into_owned(), self.get_info()))
    }

    fn get_info(&self) -> ServerConfig {
        let known = self.inner.state.borrow().known.clone();
        known.map_or_else(ServerConfig::default, |info| {
            let mut capabilities = info.capabilities.clone();
            capabilities.logging = None;
            let mut config = info.server_info.clone().into_iter().fold(ServerConfig::new(capabilities), ServerConfig::with_server_info);
            (config.instructions, config.meta) = (info.instructions.clone(), info.meta.clone());
            config
        })
    }

    fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> { Cow::Borrowed(ProtocolVersion::KNOWN_VERSIONS) }
}

impl Subscribe for Forward {
    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError> { Ok(subscribed(Arc::clone(&self.inner), self.notifier.clone(), uri.to_owned())) }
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

async fn answered(request: &mut ClientRequest, required: InputRequiredResult, context: &RequestContext<RoleServer>) -> Result<(), ErrorData> {
    let InputRequiredResult { input_requests, request_state, .. } = required;
    let asked = stream::iter(input_requests.unwrap_or_default()).then(async |(key, input)| {
        let asked = match input {
            InputRequest::CreateMessage(asked) => ServerRequest::CreateMessageRequest(asked),
            InputRequest::Elicitation(asked) => ServerRequest::ElicitRequest(asked),
            InputRequest::ListRoots(asked) => ServerRequest::ListRootsRequest(asked),
            _ => return Err(fault(ServiceError::UnexpectedResponse)),
        };
        let answer = context.peer.send_request(asked).await.map_err(fault)?;
        serde_json::to_value(answer).map(|answer| (key, answer)).map_err(internal)
    });
    let responses = asked.try_collect::<InputResponses>().await?;
    let (input_responses, state) = match request {
        ClientRequest::CallToolRequest(call) => (&mut call.params.input_responses, &mut call.params.request_state),
        ClientRequest::GetPromptRequest(get) => (&mut get.params.input_responses, &mut get.params.request_state),
        ClientRequest::ReadResourceRequest(read) => (&mut read.params.input_responses, &mut read.params.request_state),
        _ => return Err(fault(ServiceError::UnexpectedResponse)),
    };
    (*input_responses, *state) = (Some(responses).filter(|responses| !responses.is_empty()), request_state);
    Ok(())
}

async fn subscribed(inner: Arc<Inner>, notifier: broadcast::Sender<ServerNotification>, uri: String) {
    while let Some(Served { peer, info }) = inner.linked().await {
        if info.protocol_version.has_initialize() {
            if let Err(error) = peer.send_request(ClientRequest::SubscribeRequest(SubscribeRequest::new(SubscribeRequestParams::new(&uri)))).await {
                tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), uri, "server subscription refused");
            }
        } else {
            followed(peer, notifier.clone(), SubscriptionFilter::builder().resource_subscription(&uri).build()).await;
        }
        drop::<Reach>(inner.left(&info).await);
    }
}

pub(super) async fn followed(peer: Peer<RoleClient>, notifier: broadcast::Sender<ServerNotification>, filter: SubscriptionFilter) {
    let fanned = |mut notification: ServerNotification| {
        *notification.get_meta_mut() = NotificationMetaObject::default();
        if let Err(broadcast::error::SendError(unheard)) = notifier.send(notification) {
            tracing::trace!(?unheard, "server notification had no listener");
        }
    };
    let listened = async {
        let mut subscription = peer.listen(filter).await?;
        loop {
            match (subscription.next().await?, subscription.end()) {
                (Some(notification), _) => fanned(notification),
                (None, Some(SubscriptionEnd::Lagged { capacity: _ })) => {
                    subscription = peer.listen(subscription.acknowledged().clone()).await?;
                    let acknowledged = subscription.acknowledged();
                    resynced(acknowledged, acknowledged.resource_subscriptions.iter().flatten().cloned()).for_each(&fanned);
                }
                (None, end) => break tracing::debug!(?end, "server subscription ended"),
            }
        }
        Ok::<(), ServiceError>(())
    };
    listened.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server subscription failed")).await;
}
