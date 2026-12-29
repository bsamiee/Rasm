use core::future::ready;
#[cfg(feature = "http")]
use core::net::{IpAddr, SocketAddr};
#[cfg(feature = "stdio")]
use core::pin::pin;
use std::borrow::Cow;
use std::collections::btree_map::Entry;
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::error::Report;
use std::sync::nonpoison::Mutex;
use std::sync::{Arc, OnceLock, Weak};

use futures::{FutureExt as _, StreamExt as _, sink, stream};
use futures_core::future::BoxFuture;
#[cfg(feature = "http")]
use http::uri::Authority;
use itertools::Either;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResponse, CallToolResult, CancelTaskParams, CancelTaskRequest, CancelledNotification, CancelledNotificationParam, ClientNotification,
    ClientRequest, CompleteRequest, CompleteRequestParams, CompleteResult, ConstString as _, CreateTaskResult, CustomNotification, CustomRequest, CustomResult, DiscoverRequest, DiscoverResult,
    GetPromptRequest, GetPromptRequestParams, GetPromptResponse, GetPromptResult, GetSkillRequest, GetSkillRequestParams, GetSkillResult, GetTaskParams, GetTaskRequest, GetTaskResult,
    InitializeRequest, InitializeRequestParams, InitializeResult, InitializedNotification, InputRequiredResult, ListPromptsRequest, ListPromptsResult, ListResourceTemplatesRequest,
    ListResourceTemplatesResult, ListResourcesRequest, ListResourcesResult, ListSkillsRequest, ListSkillsResult, ListToolsRequest, ListToolsResult, PaginatedRequestParams, PingRequest,
    ProgressNotification, ProgressNotificationParam, PromptListChangedNotification, ProtocolVersion, ReadResourceDirectoryRequest, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult,
    ReadResourceRequest, ReadResourceRequestParams, ReadResourceResponse, ReadResourceResult, ResourceListChangedNotification, ResourceUpdatedNotification, ResourceUpdatedNotificationParam,
    RootsListChangedNotification, ServerConfig, ServerNotification, ServerResult, SubscribeRequestMethod, SubscribeRequestParams, SubscriptionFilter, ToolListChangedNotification,
    UnsubscribeRequestMethod, UnsubscribeRequestParams, UpdateTaskParams, UpdateTaskRequest,
};
use rmcp::service::{DynService, NotificationContext, RequestContext, SubscriptionContext};
#[cfg(feature = "stdio")]
use rmcp::service::{QuitReason, ServerInitializeError};
#[cfg(feature = "http")]
use rmcp::transport::streamable_http_server::SessionManager;
#[cfg(feature = "http")]
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{ErrorData, RoleServer, ServerHandler, ServiceError};
use serde_json::json;
use tokio::sync::{OnceCell, broadcast};
use tokio_stream::wrappers::BroadcastStream;
use tokio_stream::wrappers::errors::BroadcastStreamRecvError;
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::task_tracker::TaskTrackerToken;
use tokio_util::task::{AbortOnDropHandle, TaskTracker};
use tracing::Instrument as _;

use crate::McpError;
use crate::errors::refuse;
#[cfg(feature = "stdio")]
use crate::errors::{Attachment, StdioError};
use crate::telemetry::{Instrumentation, Session, Target};

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Publisher: DynService<RoleServer> + 'static {
    fn notifications(&self) -> broadcast::Receiver<ServerNotification>;

    fn accepts(&self, _uri: &str) -> Result<(), McpError> { Ok(()) }

    fn subscribe(&self, uri: &str) -> Result<BoxFuture<'static, ()>, McpError>;

    fn drain(&self) -> BoxFuture<'_, ()> { ready(()).boxed() }
}

#[derive(Debug, Default)]
struct Subscriptions {
    tracker: TaskTracker,
    resources: BTreeMap<String, Weak<DropGuard>>,
}

impl Subscriptions {
    fn retire(subscriptions: &Weak<Mutex<Self>>, uri: String, generation: &Weak<DropGuard>) -> Option<Weak<DropGuard>> {
        let shared = subscriptions.upgrade()?;
        match shared.lock().resources.entry(uri) {
            Entry::Occupied(entry) if Weak::ptr_eq(entry.get(), generation) => Some(entry.remove()),
            _ => None,
        }
    }
}

enum SubscriptionResources {
    Fixed(BTreeSet<String>),
    Legacy(Weak<Mutex<BTreeMap<String, Arc<DropGuard>>>>),
}

impl SubscriptionResources {
    fn accepts(&self, filter: &SubscriptionFilter, notification: &ServerNotification) -> bool {
        match notification {
            ServerNotification::ResourceUpdatedNotification(updated) => match self {
                Self::Fixed(uris) => uris.contains(&updated.params.uri),
                Self::Legacy(held) => held.upgrade().is_some_and(|held| held.lock().contains_key(&updated.params.uri)),
            },
            ServerNotification::ToolListChangedNotification(_) => filter.tools_list_changed == Some(true),
            ServerNotification::PromptListChangedNotification(_) => filter.prompts_list_changed == Some(true),
            ServerNotification::ResourceListChangedNotification(_) => filter.resources_list_changed == Some(true),
            _ => false,
        }
    }

    fn snapshot(&self) -> Vec<String> {
        match self {
            Self::Fixed(uris) => uris.iter().cloned().collect(),
            Self::Legacy(held) => held.upgrade().map_or_else(Vec::new, |held| held.lock().keys().cloned().collect()),
        }
    }
}

#[derive(Debug)]
pub struct Hub<S: ?Sized> {
    stopping: CancellationToken,
    requests: TaskTracker,
    subscriptions: Arc<Mutex<Subscriptions>>,
    drained: OnceCell<()>,
    pub mut(self) service: S,
}

impl<S: Publisher> Hub<S> {
    #[must_use]
    pub fn new(service: S) -> Arc<Self> { Arc::new(Self { stopping: CancellationToken::new(), requests: TaskTracker::new(), subscriptions: Arc::default(), drained: OnceCell::new(), service }) }

    #[must_use]
    pub fn connection(self: &Arc<Self>) -> Connection { Connection { hub: self.clone(), subscribed: Arc::default(), relay: OnceLock::new(), tasks: Mutex::default(), session: Session::default() } }

    // --- [TRANSPORTS]

    #[cfg(feature = "http")]
    pub fn http<M>(self: &Arc<Self>, bound: SocketAddr, sessions: Arc<M>, config: StreamableHttpServerConfig) -> StreamableHttpService<Connection, M>
    where M: SessionManager {
        let hub = self.clone();
        StreamableHttpService::new(move || Ok(hub.connection()), sessions, http_config(bound, config))
    }

    #[cfg(feature = "stdio")]
    pub async fn stdio(self: &Arc<Self>, stop: impl Future) -> Result<(), StdioError> {
        let stopping = CancellationToken::new();
        let _stopping = stopping.drop_guard_ref();
        let mut serving = pin!(serve_stdio(self.connection(), stopping.clone()));
        let served = tokio::select! {
            biased;
            _ = stop => {
                stopping.cancel();
                serving.await
            }
            served = &mut serving => served,
        };
        self.drain().await;
        served
    }
}

impl<S: Publisher + ?Sized> Hub<S> {
    fn admit(&self) -> Option<TaskTrackerToken> { (!self.requests.is_closed()).then(|| self.requests.token()).filter(|_| !self.requests.is_closed()) }

    fn subscribe(&self, uri: &str) -> Result<Arc<DropGuard>, McpError> {
        let Subscriptions { tracker, resources } = &mut *self.subscriptions.lock();
        (!tracker.is_closed()).ok_or(McpError::Stopping)?;
        match resources.get(uri).and_then(Weak::upgrade) {
            Some(active) => Ok(active),
            None => {
                let subscription = self.service.subscribe(uri)?;
                let stopping = self.stopping.child_token();
                let lease = Arc::new(stopping.clone().drop_guard());
                let generation = Arc::downgrade(&lease);
                let subscriptions = Arc::downgrade(&self.subscriptions);
                let uri = uri.to_owned();
                let span = tracing::info_span!(parent: None, "subscription", uri);
                resources.insert(uri.clone(), generation.clone());
                let watch = async move {
                    stopping.run_until_cancelled_owned(subscription).await;
                    drop(Subscriptions::retire(&subscriptions, uri, &generation));
                };
                drop(tracker.spawn(watch.instrument(span)));
                Ok(lease)
            }
        }
    }

    fn relay<T, F, E>(
        &self,
        mut filter: SubscriptionFilter,
        legacy: Option<Weak<Mutex<BTreeMap<String, Arc<DropGuard>>>>>,
        destination: T,
        send: impl Fn(T, ServerNotification) -> F + Send + 'static,
    ) -> impl Future<Output = ()> + Send + 'static
    where
        T: Send + 'static,
        F: Future<Output = Result<T, E>> + Send + 'static,
        E: core::error::Error + Send + 'static,
    {
        let resources = legacy.map_or_else(|| SubscriptionResources::Fixed(filter.resource_subscriptions.take().into_iter().flatten().collect()), SubscriptionResources::Legacy);
        let notifications = BroadcastStream::new(self.service.notifications()).flat_map(move |received| {
            stream::iter(match received {
                Ok(notification) => Either::Left(resources.accepts(&filter, &notification).then_some(notification).into_iter()),
                Err(BroadcastStreamRecvError::Lagged(_)) => Either::Right(resync(&filter, resources.snapshot())),
            })
        });
        let deliver = async move {
            notifications.map(Ok).forward(sink::unfold(destination, send)).await.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "subscription closed"));
        };
        self.stopping.clone().run_until_cancelled_owned(deliver).map(drop)
    }

    pub async fn drain(&self) {
        self.drained
            .get_or_init(async || {
                self.requests.close();
                self.requests.wait().await;
                let subscriptions = self.subscriptions.with_mut(|subscriptions| {
                    subscriptions.tracker.close();
                    subscriptions.tracker.clone()
                });
                self.stopping.cancel();
                subscriptions.wait().await;
                self.service.drain().await;
            })
            .await;
    }
}

#[derive(derive_more::Debug)]
pub struct Connection {
    #[debug(skip)]
    hub: Arc<Hub<dyn Publisher>>,
    subscribed: Arc<Mutex<BTreeMap<String, Arc<DropGuard>>>>,
    relay: OnceLock<AbortOnDropHandle<()>>,
    tasks: Mutex<HashSet<String>>,
    session: Session,
}

impl Connection {
    async fn serve(&self, method: Cow<'static, str>, target: Option<Target>, context: RequestContext<RoleServer>, request: ClientRequest) -> Result<ServerResult, ErrorData> {
        let ticket = self.hub.admit();
        let mut measured = Instrumentation::start(method, target, &context);
        let admitted = async {
            ticket.as_ref().ok_or(McpError::Stopping)?;
            let task = match &request {
                ClientRequest::GetTaskRequest(get) => Some(&get.params.task_id),
                ClientRequest::UpdateTaskRequest(update) => Some(&update.params.task_id),
                ClientRequest::CancelTaskRequest(cancel) => Some(&cancel.params.task_id),
                _ => None,
            };
            task.filter(|&id| uses_legacy_lifecycle(&context) && !self.tasks.lock().contains(id)).map_or(Ok(()), |id| Err(McpError::Task { task: id.clone() }))?;
            self.hub.service.handle_request(request, context).await
        };

        let mut outcome = admitted.instrument(measured.call.span.clone()).await;
        let meta = outcome.as_mut().ok().and_then(|answer| match answer {
            ServerResult::InitializeResult(initialized) => {
                self.session.open();
                measured.version = Some(initialized.protocol_version.clone());
                None
            }
            ServerResult::CallToolResult(CallToolResult { meta, is_error, .. }) => {
                measured.failed = *is_error == Some(true);
                Some(meta)
            }
            ServerResult::CreateTaskResult(CreateTaskResult { meta, task, .. }) => {
                measured.version.as_ref().is_none_or(ProtocolVersion::has_initialize).then(|| self.tasks.lock().insert(task.task_id.clone()));
                Some(meta)
            }
            ServerResult::DiscoverResult(DiscoverResult { meta, .. })
            | ServerResult::ListToolsResult(ListToolsResult { meta, .. })
            | ServerResult::InputRequiredResult(InputRequiredResult { meta, .. })
            | ServerResult::ListPromptsResult(ListPromptsResult { meta, .. })
            | ServerResult::GetPromptResult(GetPromptResult { meta, .. })
            | ServerResult::ListResourcesResult(ListResourcesResult { meta, .. })
            | ServerResult::ListResourceTemplatesResult(ListResourceTemplatesResult { meta, .. })
            | ServerResult::ReadResourceResult(ReadResourceResult { meta, .. })
            | ServerResult::CompleteResult(CompleteResult { meta, .. })
            | ServerResult::GetTaskResult(GetTaskResult { meta, .. })
            | ServerResult::ListSkillsResult(ListSkillsResult { meta, .. })
            | ServerResult::GetSkillResult(GetSkillResult { meta, .. }) => Some(meta),
            _ => None,
        });
        drop(meta.and_then(|meta| meta.get_or_insert_default().insert("io.modelcontextprotocol/serverInfo".to_owned(), json!(self.hub.service.get_info().server_info))));
        measured.finish(outcome)
    }

    async fn serve_subscription(&self, method: &'static str, uri: String, context: RequestContext<RoleServer>, apply: impl FnOnce() -> Result<(), ErrorData>) -> Result<(), ErrorData> {
        let ticket = self.hub.admit();
        let measured = Instrumentation::start(Cow::Borrowed(method), Some(Target::Resource(uri)), &context);
        let result = async {
            ticket.as_ref().ok_or(McpError::Stopping)?;
            apply()
        }
        .instrument(measured.call.span.clone())
        .await;
        measured.finish(result)
    }

    async fn notify(&self, notification: ClientNotification, context: NotificationContext<RoleServer>) {
        self.hub.service.handle_notification(notification, context).await.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "notification handler failed"));
    }
}

macro_rules! serve {
    (@build new $request:ident, $params:ident) => { $request::new($params) };
    (@build optional $request:ident, $params:ident) => { $request { params: $params, ..Default::default() } };
    (@build unit $request:ident,) => { $request::default() };
    (@build raw $request:ident, $params:ident) => { $params };
    (@target) => { None };
    (@target $target:expr) => { Some($target) };
    (@name raw $request:ident) => { Cow::Owned($request.method.clone()) };
    (@name $build:ident $request:ident) => { Cow::Borrowed($request.method.as_str()) };
    (@binding (), $result:ident) => { _ };
    (@binding $answer:ty, $result:ident) => { $result };
    (@answer (), $result:ident) => { () };
    (@answer $answer:ty, $result:ident) => { $result.into() };
    (@notifications $($method:ident($($notification:ident: $event:ty)?) $build:ident $wire:ident;)*) => {$(
        async fn $method(&self, $($notification: $event,)? context: NotificationContext<RoleServer>) {
            self.notify(ClientNotification::$wire(serve!(@build $build $wire, $($notification)?)), context).await;
        }
    )*};
    ($($method:ident($($request:ident: $params:ty)?) $build:ident $wire:ident -> $answer:tt $(, target $target:expr)? => { $($variant:ident),+ };)*) => {$(
        async fn $method(&self, $($request: $params,)? context: RequestContext<RoleServer>) -> Result<$answer, ErrorData> {
            let target = serve!(@target $($target)?);
            let wire = serve!(@build $build $wire, $($request)?);
            match self.serve(serve!(@name $build wire), target, context, ClientRequest::$wire(wire)).await? {
                $(ServerResult::$variant(serve!(@binding $answer, result)) => Ok(serve!(@answer $answer, result)),)+
                _ => Err(refuse(ServiceError::UnexpectedResponse)),
            }
        }
    )*};
}

impl ServerHandler for Connection {
    fn get_info(&self) -> ServerConfig { self.hub.service.get_info() }

    fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> { self.hub.service.supported_protocol_versions() }

    // --- [REQUESTS]

    serve! {
        initialize(request: InitializeRequestParams) new InitializeRequest -> InitializeResult => { InitializeResult };
        ping() unit PingRequest -> () => { EmptyResult };
        discover() unit DiscoverRequest -> DiscoverResult => { DiscoverResult };

        list_tools(request: Option<PaginatedRequestParams>) optional ListToolsRequest -> ListToolsResult => { ListToolsResult };
        call_tool(request: CallToolRequestParams) new CallToolRequest -> CallToolResponse,
            target Target::Tool(request.name.clone()) => { CallToolResult, CreateTaskResult, InputRequiredResult };

        list_prompts(request: Option<PaginatedRequestParams>) optional ListPromptsRequest -> ListPromptsResult => { ListPromptsResult };
        get_prompt(request: GetPromptRequestParams) new GetPromptRequest -> GetPromptResponse,
            target Target::Prompt(request.name.clone()) => { GetPromptResult, InputRequiredResult };

        list_resources(request: Option<PaginatedRequestParams>) optional ListResourcesRequest -> ListResourcesResult => { ListResourcesResult };
        list_resource_templates(request: Option<PaginatedRequestParams>) optional ListResourceTemplatesRequest -> ListResourceTemplatesResult => { ListResourceTemplatesResult };
        read_resource(request: ReadResourceRequestParams) new ReadResourceRequest -> ReadResourceResponse,
            target Target::Resource(request.uri.clone()) => { ReadResourceResult, InputRequiredResult };
        read_resource_directory(request: ReadResourceDirectoryRequestParams) new ReadResourceDirectoryRequest -> ReadResourceDirectoryResult => { ListResourcesResult };

        complete(request: CompleteRequestParams) new CompleteRequest -> CompleteResult => { CompleteResult };

        get_task(request: GetTaskParams) new GetTaskRequest -> GetTaskResult => { GetTaskResult };
        update_task(request: UpdateTaskParams) new UpdateTaskRequest -> () => { TaskAckResult, EmptyResult };
        cancel_task(request: CancelTaskParams) new CancelTaskRequest -> () => { TaskAckResult, EmptyResult };

        list_skills(request: Option<PaginatedRequestParams>) optional ListSkillsRequest -> ListSkillsResult => { ListSkillsResult };
        get_skill(request: GetSkillRequestParams) new GetSkillRequest -> GetSkillResult => { GetSkillResult };

        on_custom_request(request: CustomRequest) raw CustomRequest -> CustomResult => { CustomResult };
    }

    // --- [SUBSCRIPTIONS]

    async fn subscribe(&self, request: SubscribeRequestParams, context: RequestContext<RoleServer>) -> Result<(), ErrorData> {
        self.serve_subscription(SubscribeRequestMethod::VALUE, request.uri.clone(), context, || {
            let subscribable = ServerHandler::get_info(self).capabilities.resources.and_then(|resources| resources.subscribe) == Some(true);
            subscribable.ok_or_else(ErrorData::method_not_found::<SubscribeRequestMethod>)?;
            let held = self.hub.subscribe(&request.uri)?;
            drop(self.subscribed.with_mut(|uris| uris.insert(request.uri, held)));
            Ok(())
        })
        .await
    }

    async fn unsubscribe(&self, request: UnsubscribeRequestParams, context: RequestContext<RoleServer>) -> Result<(), ErrorData> {
        self.serve_subscription(UnsubscribeRequestMethod::VALUE, request.uri.clone(), context, || {
            drop(self.subscribed.with_mut(|uris| uris.remove(&request.uri)));
            Ok(())
        })
        .await
    }

    fn accepted_subscription_filter(&self, requested: &SubscriptionFilter) -> Option<SubscriptionFilter> {
        let mut filter = requested.supported_by(&ServerHandler::get_info(self).capabilities);
        let accepted = |uri: &String| {
            let active = self.hub.subscriptions.lock().resources.get(uri).is_some_and(|held| held.strong_count() > 0);
            active || self.hub.service.accepts(uri).inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), uri, "subscription refused")).is_ok()
        };
        filter.resource_subscriptions.iter_mut().for_each(|uris| uris.retain(accepted));
        Some(filter)
    }

    async fn listen(&self, context: SubscriptionContext) -> Result<(), ErrorData> {
        let _admitted = self.hub.subscriptions.with_mut(|subscriptions| (!subscriptions.tracker.is_closed()).then(|| subscriptions.tracker.token())).ok_or(McpError::Stopping)?;
        let notifications = Box::pin(self.hub.relay(context.accepted().clone(), None, context.sink().clone(), async |sink, notification| sink.send(notification).await.map(|()| sink)));
        let _leases = context.accepted().resource_subscriptions.iter().flatten().map(|uri| self.hub.subscribe(uri)).collect::<Result<Vec<_>, _>>()?;
        context.request_context().ct.run_until_cancelled(notifications).await;
        Ok(())
    }

    // --- [NOTIFICATIONS]

    async fn on_initialized(&self, context: NotificationContext<RoleServer>) {
        let relay = |tracker: &TaskTracker| {
            let filter = SubscriptionFilter::builder().tools_list_changed().prompts_list_changed().resources_list_changed().build().supported_by(&ServerHandler::get_info(self).capabilities);
            let notifications =
                self.hub.relay(filter, Some(Arc::downgrade(&self.subscribed)), context.peer.clone(), async |peer, notification| peer.send_notification(notification).await.map(|()| peer));
            AbortOnDropHandle::new(tracker.spawn(notifications))
        };
        self.hub.subscriptions.with_mut(|subscriptions| {
            (!subscriptions.tracker.is_closed()).then(|| self.relay.get_or_init(|| relay(&subscriptions.tracker)));
        });
        self.notify(ClientNotification::InitializedNotification(InitializedNotification::default()), context).await;
    }

    serve! {
        @notifications
        on_cancelled(notification: CancelledNotificationParam) new CancelledNotification;
        on_progress(notification: ProgressNotificationParam) new ProgressNotification;
        on_roots_list_changed() unit RootsListChangedNotification;
        on_custom_notification(notification: CustomNotification) raw CustomNotification;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[macro_export]
macro_rules! implementation {
    () => {
        $crate::Implementation::new(::core::env!("CARGO_PKG_NAME"), ::core::env!("CARGO_PKG_VERSION")).with_description(::core::env!("CARGO_PKG_DESCRIPTION"))
    };
}

#[must_use]
pub fn uses_legacy_lifecycle(context: &RequestContext<RoleServer>) -> bool { context.protocol_version().is_none_or(|version| version.has_initialize()) }

pub fn negotiate_initialize(info: ServerConfig, versions: Cow<'static, [ProtocolVersion]>, request: &InitializeRequestParams) -> Result<InitializeResult, ErrorData> {
    struct Negotiator(ServerConfig, Cow<'static, [ProtocolVersion]>);
    impl ServerHandler for Negotiator {
        fn get_info(&self) -> ServerConfig { self.0.clone() }
        fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> { self.1.clone() }
    }
    Negotiator(info, versions).negotiate_initialize(request)
}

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

#[cfg(feature = "http")]
fn http_config(bound: SocketAddr, mut config: StreamableHttpServerConfig) -> StreamableHttpServerConfig {
    let endpoint = bound.ip().to_string();
    (!config.allowed_hosts.contains(&endpoint)).then(|| config.allowed_hosts.push(endpoint));
    let origin_authority = |host: &String| match host.parse::<IpAddr>() {
        Ok(ip) => Some(SocketAddr::new(ip, bound.port()).to_string()),
        Err(_) => {
            let authority = host.parse::<Authority>().inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), host, "invalid origin authority")).ok()?;
            Some(match authority.port_u16() {
                Some(_) => authority.to_string(),
                None => format!("{authority}:{}", bound.port()),
            })
        }
    };
    let derived = config.allowed_origins.is_empty().then_some(&config.allowed_hosts).into_iter().flatten().filter_map(origin_authority);
    config.allowed_origins.extend(derived.flat_map(|authority| ["http", "https"].map(|scheme| format!("{scheme}://{authority}"))));
    config
}

#[cfg(feature = "stdio")]
async fn serve_stdio(connection: Connection, stopping: CancellationToken) -> Result<(), StdioError> {
    let attached = |attachment| move |source| StdioError::Attachment { attachment, source };
    #[cfg(unix)]
    rasm_processes::stdio::detach().map_err(attached(Attachment::Terminal))?;
    let streams = rasm_processes::stdio::streams().map_err(attached(Attachment::Streams))?;
    match Box::pin(rmcp::ServiceExt::serve_with_ct(connection, streams, stopping)).await {
        Ok(running) => match running.waiting().await {
            Err(source) | Ok(QuitReason::JoinError(source)) => Err(StdioError::Serve { source }),
            Ok(_) => Ok(()),
        },
        Err(ServerInitializeError::Cancelled) => Ok(()),
        Err(source) => Err(StdioError::Initialize { source: Box::new(source) }),
    }
}
