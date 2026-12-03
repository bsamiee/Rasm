#[cfg(feature = "http")]
use core::iter;
#[cfg(feature = "http")]
use core::net::{AddrParseError, IpAddr, SocketAddr};
use std::borrow::Cow;
use std::collections::{BTreeMap, HashSet};
use std::error::Report;
use std::sync::nonpoison::Mutex;
use std::sync::{Arc, OnceLock, Weak};

use futures::{FutureExt as _, Stream, StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use itertools::Either;
#[cfg(feature = "http")]
use itertools::Itertools as _;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::model::{
    CallToolRequestMethod, CallToolRequestParams, CallToolResponse, CallToolResult, CancelTaskMethod, CancelTaskParams, CancelledNotificationParam, CompleteRequestMethod, CompleteRequestParams,
    CompleteResult, ConstString as _, CreateTaskResult, CustomNotification, CustomRequest, CustomResult, DiscoverRequestMethod, DiscoverResult, GetPromptRequestMethod, GetPromptRequestParams,
    GetPromptResponse, GetPromptResult, GetSkillRequestMethod, GetSkillRequestParams, GetSkillResult, GetTaskMethod, GetTaskParams, GetTaskResult, InitializeRequestParams, InitializeResult,
    InitializeResultMethod, InputRequiredResult, ListPromptsRequestMethod, ListPromptsResult, ListResourceTemplatesRequestMethod, ListResourceTemplatesResult, ListResourcesRequestMethod,
    ListResourcesResult, ListSkillsRequestMethod, ListSkillsResult, ListToolsRequestMethod, ListToolsResult, MetaObject, PaginatedRequestParams, PingRequestMethod, ProgressNotificationParam,
    PromptListChangedNotification, ProtocolVersion, ReadResourceDirectoryRequestMethod, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequestMethod,
    ReadResourceRequestParams, ReadResourceResponse, ReadResourceResult, ResourceListChangedNotification, ResourceUpdatedNotification, ResourceUpdatedNotificationParam, ResourcesCapability,
    ServerCapabilities, ServerConfig, ServerNotification, SubscribeRequestMethod, SubscribeRequestParams, SubscriptionFilter, Task, Tool, ToolListChangedNotification, UnsubscribeRequestMethod,
    UnsubscribeRequestParams, UpdateTaskMethod, UpdateTaskParams,
};
use rmcp::service::{NotificationContext, RequestContext, SubscriptionContext};
#[cfg(feature = "http")]
use rmcp::transport::streamable_http_server::SessionManager;
#[cfg(feature = "http")]
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{ErrorData, RoleServer, ServerHandler};
use tokio::sync::{broadcast, watch};
use tokio_stream::wrappers::BroadcastStream;
use tokio_stream::wrappers::errors::BroadcastStreamRecvError;
use tokio_util::sync::CancellationToken;
use tokio_util::task::{AbortOnDropHandle, TaskTracker};
use tracing::Instrument as _;

use crate::telemetry::{Instrumentation, Session, Target};
#[cfg(feature = "stdio")]
use crate::{Attachment, StdioError};
use crate::{HubService, McpError, uses_legacy_lifecycle};

// --- [TYPES] ---------------------------------------------------------------------------

type SubscriptionTasks = BTreeMap<String, Arc<AbortOnDropHandle<()>>>;

pub(crate) trait Answer {
    fn meta(&mut self) -> Option<&mut Option<MetaObject>> { None }

    fn failed(&self) -> bool { false }

    fn negotiated(&self) -> Option<&ProtocolVersion> { None }
}

macro_rules! answers {
    ($($answer:ty),*) => {$(
        impl Answer for $answer {
            fn meta(&mut self) -> Option<&mut Option<MetaObject>> { Some(&mut self.meta) }
        }
    )*};
}

answers!(
    DiscoverResult,
    CompleteResult,
    GetPromptResult,
    ListPromptsResult,
    ListResourcesResult,
    ListResourceTemplatesResult,
    ReadResourceResult,
    ListToolsResult,
    CallToolResult,
    InputRequiredResult,
    CreateTaskResult,
    GetTaskResult,
    ListSkillsResult,
    GetSkillResult
);

impl Answer for () {}

impl Answer for InitializeResult {
    fn meta(&mut self) -> Option<&mut Option<MetaObject>> { Some(&mut self.meta) }

    fn negotiated(&self) -> Option<&ProtocolVersion> { Some(&self.protocol_version) }
}

impl Answer for CustomResult {}

impl Answer for CallToolResponse {
    fn meta(&mut self) -> Option<&mut Option<MetaObject>> {
        match self {
            Self::Complete(result) => result.meta(),
            Self::InputRequired(result) => result.meta(),
            Self::Task(result) => result.meta(),
            _ => None,
        }
    }

    fn failed(&self) -> bool { matches!(self, Self::Complete(CallToolResult { is_error: Some(true), .. })) }
}

impl Answer for GetPromptResponse {
    fn meta(&mut self) -> Option<&mut Option<MetaObject>> {
        match self {
            Self::Complete(result) => result.meta(),
            Self::InputRequired(result) => result.meta(),
            _ => None,
        }
    }
}

impl Answer for ReadResourceResponse {
    fn meta(&mut self) -> Option<&mut Option<MetaObject>> {
        match self {
            Self::Complete(result) => result.meta(),
            Self::InputRequired(result) => result.meta(),
            _ => None,
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct Hub<S> {
    service: S,
    notifier: broadcast::Sender<ServerNotification>,
    stopping: CancellationToken,
    requests: TaskTracker,
    subscriptions: TaskTracker,
    subscribers: Mutex<BTreeMap<String, Weak<AbortOnDropHandle<()>>>>,
}

impl<S> Hub<S>
where S: HubService
{
    pub async fn new<X>(build: impl AsyncFnOnce(broadcast::Sender<ServerNotification>) -> Result<S, X>) -> Result<Arc<Self>, X> {
        let notifier = broadcast::Sender::new(64);
        let service = build(notifier.clone()).await?;
        Ok(Arc::new(Self { service, notifier, stopping: CancellationToken::new(), requests: TaskTracker::new(), subscriptions: TaskTracker::new(), subscribers: Mutex::default() }))
    }

    pub const fn service(&self) -> &S { &self.service }

    #[must_use]
    pub fn connection(self: &Arc<Self>) -> Connection<S> {
        Connection { hub: Arc::clone(self), subscribed: watch::Sender::default(), accepted: Mutex::default(), relay: OnceLock::new(), tasks: Mutex::default(), session: Session::default() }
    }

    #[cfg(feature = "http")]
    pub fn http<M>(self: &Arc<Self>, bound: SocketAddr, sessions: Arc<M>, config: StreamableHttpServerConfig) -> StreamableHttpService<Connection<S>, M>
    where
        S: ServerHandler,
        M: SessionManager,
    {
        let hosts = Vec::from_iter(iter::chain(config.allowed_hosts.iter().cloned(), [bound.ip().to_string()]).unique());
        let authorities = hosts.iter().map(|host| match host.parse::<IpAddr>() {
            Ok(ip) => SocketAddr::new(ip, bound.port()).to_string(),
            Err(AddrParseError { .. }) => format!("{host}:{}", bound.port()),
        });
        let origins = Vec::from_iter(authorities.cartesian_product(["http", "https"]).map(|(authority, scheme)| format!("{scheme}://{authority}")));
        let hub = Arc::clone(self);
        StreamableHttpService::new(move || Ok(hub.connection()), sessions, config.with_allowed_hosts(hosts).with_allowed_origins(origins))
    }

    #[cfg(feature = "stdio")]
    pub async fn stdio(self: &Arc<Self>, stop: impl Future<Output = ()>) -> Result<(), StdioError>
    where S: ServerHandler {
        let attached = |attachment| move |source| StdioError::Attachment { attachment, source };
        #[cfg(unix)]
        rasm_process::detach().map_err(attached(Attachment::Terminal))?;
        let streams = rasm_process::standard(None).map_err(attached(Attachment::Streams))?;
        let running = Box::pin(rmcp::ServiceExt::serve(self.connection(), streams)).await.map_err(|source| StdioError::Initialize { source: Box::new(source) })?;
        tokio::select! {
            () = stop => (),
            waited = running.waiting() => waited.map_or_else(|error| tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(error), "service task failed"), drop),
        }
        self.drain().await;
        Ok(())
    }

    pub async fn drain(&self) {
        self.requests.close();
        self.requests.wait().await;
        self.service.drain().await;
        self.stopping.cancel();
        self.subscriptions.close();
        self.subscriptions.wait().await;
    }

    fn subscribe(&self, uri: &str) -> Result<Arc<AbortOnDropHandle<()>>, McpError> {
        self.subscribers.with_mut(|subscribers| {
            subscribers.get(uri).and_then(Weak::upgrade).filter(|held| !held.is_finished()).map_or_else(
                || {
                    let subscribed = self.stopping.clone().run_until_cancelled_owned(self.service.subscribe(uri)?).map(drop).instrument(tracing::info_span!(parent: None, "subscription", uri));
                    let held = Arc::new(AbortOnDropHandle::new(self.subscriptions.spawn(subscribed)));
                    subscribers.retain(|_, other| other.strong_count() > 0);
                    subscribers.insert(uri.to_owned(), Arc::downgrade(&held));
                    Ok(held)
                },
                Ok,
            )
        })
    }

    fn subscribe_all<'uri>(&self, uris: impl IntoIterator<Item = &'uri String>) -> SubscriptionTasks {
        uris.into_iter()
            .filter_map(|uri| self.subscribe(uri).map(|held| (uri.clone(), held)).inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "subscription refused")).ok())
            .collect()
    }

    fn listen(&self, filter: SubscriptionFilter, held: watch::Receiver<SubscriptionTasks>) -> impl Stream<Item = ServerNotification> + Send + 'static {
        BroadcastStream::new(self.notifier.subscribe()).flat_map(move |received| {
            let selected = match received {
                Ok(ServerNotification::ResourceUpdatedNotification(updated)) if held.borrow().contains_key(&updated.params.uri) => Either::Left(Some(updated.into())),
                Ok(notification @ ServerNotification::ToolListChangedNotification(_)) if filter.tools_list_changed == Some(true) => Either::Left(Some(notification)),
                Ok(notification @ ServerNotification::PromptListChangedNotification(_)) if filter.prompts_list_changed == Some(true) => Either::Left(Some(notification)),
                Ok(notification @ ServerNotification::ResourceListChangedNotification(_)) if filter.resources_list_changed == Some(true) => Either::Left(Some(notification)),
                Ok(_) => Either::Left(None),
                Err(BroadcastStreamRecvError::Lagged(_)) => Either::Right(resync(&filter, Vec::from_iter(held.borrow().keys().cloned()))),
            };
            stream::iter(selected.map_left(Option::into_iter))
        })
    }
}

#[derive(Debug)]
pub struct Connection<S> {
    hub: Arc<Hub<S>>,
    subscribed: watch::Sender<SubscriptionTasks>,
    accepted: Mutex<SubscriptionTasks>,
    relay: OnceLock<AbortOnDropHandle<()>>,
    tasks: Mutex<HashSet<String>>,
    session: Session,
}

impl<S> Connection<S>
where S: ServerHandler + HubService
{
    async fn serve<R>(&self, measured: Instrumentation, context: RequestContext<RoleServer>, call: impl AsyncFnOnce(RequestContext<RoleServer>) -> Result<R, ErrorData>) -> Result<R, ErrorData>
    where R: Answer {
        let _admitted = self.hub.requests.token();
        let admitted = async {
            (!self.hub.requests.is_closed()).ok_or(McpError::Stopping)?;
            call(context).await
        };
        let mut answer = measured.run(admitted).await?;
        if let Some(meta) = answer.meta()
            && let Some(identity) = DiscoverResult::new(Vec::new(), ServerCapabilities::default()).with_server_info(ServerHandler::get_info(&self.hub.service).server_info).meta
        {
            meta.get_or_insert_default().extend(identity);
        }
        Ok(answer)
    }
}

macro_rules! serve {
    ($($method:ident($($request:ident: $params:ty)?) -> $answer:ty = $name:expr, $target:expr $(, owner $owner:ident . $task:ident)?;)*) => {$(
        async fn $method(&self, $($request: $params,)? context: RequestContext<RoleServer>) -> Result<$answer, ErrorData> {
            let measured = Instrumentation::start($name, $target, &context);
            self.serve(measured, context, async |context| {
                $(
                    let owned = !uses_legacy_lifecycle(&context) || self.tasks.lock().contains(&$owner.$task);
                    owned.ok_or_else(|| McpError::Task { task: $owner.$task.clone() })?;
                )?
                self.hub.service.$method($($request,)? context).await
            })
            .await
        }
    )*};
}

impl<S> ServerHandler for Connection<S>
where S: ServerHandler + HubService
{
    serve! {
        ping() -> () = PingRequestMethod::VALUE, None;
        discover() -> DiscoverResult = DiscoverRequestMethod::VALUE, None;
        complete(request: CompleteRequestParams) -> CompleteResult = CompleteRequestMethod::VALUE, None;
        get_prompt(request: GetPromptRequestParams) -> GetPromptResponse = GetPromptRequestMethod::VALUE, Some(Target::Prompt(request.name.clone()));
        list_prompts(request: Option<PaginatedRequestParams>) -> ListPromptsResult = ListPromptsRequestMethod::VALUE, None;
        list_resources(request: Option<PaginatedRequestParams>) -> ListResourcesResult = ListResourcesRequestMethod::VALUE, None;
        list_resource_templates(request: Option<PaginatedRequestParams>) -> ListResourceTemplatesResult = ListResourceTemplatesRequestMethod::VALUE, None;
        read_resource(request: ReadResourceRequestParams) -> ReadResourceResponse = ReadResourceRequestMethod::VALUE, Some(Target::Resource(request.uri.clone()));
        list_tools(request: Option<PaginatedRequestParams>) -> ListToolsResult = ListToolsRequestMethod::VALUE, None;
        on_custom_request(request: CustomRequest) -> CustomResult = &request.method, None;
        get_task(request: GetTaskParams) -> GetTaskResult = GetTaskMethod::VALUE, None, owner request.task_id;
        update_task(request: UpdateTaskParams) -> () = UpdateTaskMethod::VALUE, None, owner request.task_id;
        cancel_task(request: CancelTaskParams) -> () = CancelTaskMethod::VALUE, None, owner request.task_id;
        list_skills(request: Option<PaginatedRequestParams>) -> ListSkillsResult = ListSkillsRequestMethod::VALUE, None;
        get_skill(request: GetSkillRequestParams) -> GetSkillResult = GetSkillRequestMethod::VALUE, None;
        read_resource_directory(request: ReadResourceDirectoryRequestParams) -> ReadResourceDirectoryResult = ReadResourceDirectoryRequestMethod::VALUE, None;
    }

    fn get_info(&self) -> ServerConfig { ServerHandler::get_info(&self.hub.service) }

    fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> { ServerHandler::supported_protocol_versions(&self.hub.service) }

    fn get_tool(&self, name: &str) -> Option<Tool> { self.hub.service.get_tool(name) }

    async fn initialize(&self, request: InitializeRequestParams, context: RequestContext<RoleServer>) -> Result<InitializeResult, ErrorData> {
        let measured = Instrumentation::start(InitializeResultMethod::VALUE, None, &context);
        let initialized = self.serve(measured, context, async |admitted| self.hub.service.initialize(request, admitted).await).await;
        initialized.inspect(|result| self.session.open(result))
    }

    async fn call_tool(&self, request: CallToolRequestParams, context: RequestContext<RoleServer>) -> Result<CallToolResponse, ErrorData> {
        let measured = Instrumentation::start(CallToolRequestMethod::VALUE, Some(Target::Tool(request.name.to_string())), &context);
        let response = self.serve(measured, context, async |admitted| self.hub.service.call_tool(request, admitted).await).await?;
        if let CallToolResponse::Task(CreateTaskResult { task: Task { task_id, .. }, .. }) = &response {
            self.tasks.lock().insert(task_id.clone());
        }
        Ok(response)
    }

    async fn subscribe(&self, request: SubscribeRequestParams, context: RequestContext<RoleServer>) -> Result<(), ErrorData> {
        let measured = Instrumentation::start(SubscribeRequestMethod::VALUE, Some(Target::Resource(request.uri.clone())), &context);
        self.serve(measured, context, async |_| match ServerHandler::get_info(self).capabilities.resources {
            Some(ResourcesCapability { subscribe: Some(true), .. }) =>
                self.hub.subscribe(&request.uri).map(|held| self.subscribed.send_modify(|uris| drop(uris.insert(request.uri, held)))).map_err(ErrorData::from),
            Some(_) | None => Err(ErrorData::method_not_found::<SubscribeRequestMethod>()),
        })
        .await
    }

    async fn unsubscribe(&self, request: UnsubscribeRequestParams, context: RequestContext<RoleServer>) -> Result<(), ErrorData> {
        let measured = Instrumentation::start(UnsubscribeRequestMethod::VALUE, Some(Target::Resource(request.uri.clone())), &context);
        self.serve(measured, context, async |_| {
            self.subscribed.send_if_modified(|uris| uris.remove(&request.uri).is_some());
            Ok(())
        })
        .await
    }

    fn accepted_subscription_filter(&self, requested: &SubscriptionFilter) -> Option<SubscriptionFilter> {
        let mut filter = requested.supported_by(&ServerHandler::get_info(self).capabilities);
        filter.resource_subscriptions = filter.resource_subscriptions.take().map(|uris| {
            let held = self.hub.subscribe_all(&uris);
            let kept = Vec::from_iter(held.keys().cloned());
            self.accepted.with_mut(|accepted| accepted.extend(held));
            kept
        });
        Some(filter)
    }

    async fn listen(&self, context: SubscriptionContext) -> Result<(), ErrorData> {
        let held = self.hub.subscribe_all(context.accepted().resource_subscriptions.iter().flatten());
        self.accepted.with_mut(|accepted| accepted.retain(|uri, _| !held.contains_key(uri)));
        let notifications = self.hub.listen(context.accepted().clone(), watch::channel(held).1).take_until(self.hub.stopping.cancelled()).take_until(context.cancelled());
        let sent = notifications.map(Ok).try_for_each(|notification| context.sink().send(notification));
        sent.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "subscription closed")).await;
        Ok(())
    }

    async fn on_initialized(&self, context: NotificationContext<RoleServer>) {
        self.relay.get_or_init(|| {
            let filter = SubscriptionFilter::builder().tools_list_changed().prompts_list_changed().resources_list_changed().build().supported_by(&ServerHandler::get_info(self).capabilities);
            let notifications = self.hub.listen(filter, self.subscribed.subscribe()).take_until(self.hub.stopping.clone().cancelled_owned());
            let peer = context.peer.clone();
            let sent = async move { notifications.map(Ok).try_for_each(|notification| peer.send_notification(notification)).await };
            AbortOnDropHandle::new(self.hub.subscriptions.spawn(sent.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "connection closed"))))
        });
        self.hub.service.on_initialized(context).await;
    }

    fn on_cancelled(&self, notification: CancelledNotificationParam, context: NotificationContext<RoleServer>) -> impl Future<Output = ()> + Send + '_ {
        self.hub.service.on_cancelled(notification, context)
    }

    fn on_progress(&self, notification: ProgressNotificationParam, context: NotificationContext<RoleServer>) -> impl Future<Output = ()> + Send + '_ {
        self.hub.service.on_progress(notification, context)
    }

    fn on_roots_list_changed(&self, context: NotificationContext<RoleServer>) -> impl Future<Output = ()> + Send + '_ { self.hub.service.on_roots_list_changed(context) }

    fn on_custom_notification(&self, notification: CustomNotification, context: NotificationContext<RoleServer>) -> impl Future<Output = ()> + Send + '_ {
        self.hub.service.on_custom_notification(notification, context)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn resync<U>(filter: &SubscriptionFilter, uris: U) -> impl Iterator<Item = ServerNotification> + use<U>
where U: IntoIterator<Item = String> {
    [
        (filter.tools_list_changed, ToolListChangedNotification::default().into()),
        (filter.prompts_list_changed, PromptListChangedNotification::default().into()),
        (filter.resources_list_changed, ResourceListChangedNotification::default().into()),
    ]
    .into_iter()
    .filter_map(|(listed, notification)| (listed == Some(true)).then_some(notification))
    .chain(uris.into_iter().map(|uri| ResourceUpdatedNotification::new(ResourceUpdatedNotificationParam::new(uri)).into()))
}
