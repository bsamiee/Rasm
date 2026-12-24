use core::fmt;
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

use futures::future::BoxFuture;
use futures::{FutureExt as _, StreamExt as _, sink, stream};
#[cfg(feature = "http")]
use http::uri::Authority;
use itertools::Either;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::model::{
    CallToolRequest, CallToolRequestMethod, CallToolRequestParams, CallToolResponse, CallToolResult, CancelTaskMethod, CancelTaskParams, CancelTaskRequest, CancelledNotification,
    CancelledNotificationParam, ClientNotification, ClientRequest, CompleteRequest, CompleteRequestMethod, CompleteRequestParams, CompleteResult, ConstString as _, CreateTaskResult,
    CustomNotification, CustomRequest, CustomResult, DiscoverRequest, DiscoverRequestMethod, DiscoverResult, GetPromptRequest, GetPromptRequestMethod, GetPromptRequestParams, GetPromptResponse,
    GetPromptResult, GetSkillRequest, GetSkillRequestMethod, GetSkillRequestParams, GetSkillResult, GetTaskMethod, GetTaskParams, GetTaskRequest, GetTaskResult, InitializeRequest,
    InitializeRequestParams, InitializeResult, InitializeResultMethod, InitializedNotification, InputRequiredResult, ListPromptsRequest, ListPromptsRequestMethod, ListPromptsResult,
    ListResourceTemplatesRequest, ListResourceTemplatesRequestMethod, ListResourceTemplatesResult, ListResourcesRequest, ListResourcesRequestMethod, ListResourcesResult, ListSkillsRequest,
    ListSkillsRequestMethod, ListSkillsResult, ListToolsRequest, ListToolsRequestMethod, ListToolsResult, PaginatedRequestParams, PingRequest, PingRequestMethod, ProgressNotification,
    ProgressNotificationParam, PromptListChangedNotification, ProtocolVersion, ReadResourceDirectoryRequest, ReadResourceDirectoryRequestMethod, ReadResourceDirectoryRequestParams,
    ReadResourceDirectoryResult, ReadResourceRequest, ReadResourceRequestMethod, ReadResourceRequestParams, ReadResourceResponse, ReadResourceResult, ResourceListChangedNotification,
    ResourceUpdatedNotification, ResourceUpdatedNotificationParam, RootsListChangedNotification, ServerConfig, ServerNotification, ServerResult, SubscribeRequestMethod, SubscribeRequestParams,
    SubscriptionFilter, ToolListChangedNotification, UnsubscribeRequestMethod, UnsubscribeRequestParams, UpdateTaskMethod, UpdateTaskParams, UpdateTaskRequest,
};
use rmcp::service::{DynService, NotificationContext, RequestContext, SubscriptionContext};
#[cfg(feature = "stdio")]
use rmcp::service::{QuitReason, ServerInitializeError};
#[cfg(feature = "http")]
use rmcp::transport::streamable_http_server::SessionManager;
#[cfg(feature = "http")]
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{ErrorData, RoleServer, ServerHandler, Service, ServiceError};
use serde_json::json;
use tokio::sync::{OnceCell, broadcast};
use tokio_stream::wrappers::BroadcastStream;
use tokio_stream::wrappers::errors::BroadcastStreamRecvError;
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::{AbortOnDropHandle, TaskTracker};
use tracing::Instrument as _;

use crate::McpError;
#[cfg(all(unix, feature = "stdio"))]
use crate::errors::Attachment;
#[cfg(feature = "stdio")]
use crate::errors::StdioError;
use crate::errors::refuse;
use crate::telemetry::{Instrumentation, Session, Target};

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Publisher: Service<RoleServer> {
    fn accepts(&self, _uri: &str) -> Result<(), McpError> { Ok(()) }

    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError>;

    fn drain(&self) -> impl Future<Output = ()> + Send { ready(()) }
}

trait Publish: Send + Sync + 'static {
    fn accepts(&self, uri: &str) -> Result<(), McpError>;
    fn subscribe(&self, uri: &str) -> Result<BoxFuture<'static, ()>, McpError>;
    fn drain(&self) -> BoxFuture<'_, ()>;
}

impl<S: Publisher> Publish for S {
    fn accepts(&self, uri: &str) -> Result<(), McpError> { Publisher::accepts(self, uri) }
    fn subscribe(&self, uri: &str) -> Result<BoxFuture<'static, ()>, McpError> { Publisher::subscribe(self, uri).map(futures::FutureExt::boxed) }
    fn drain(&self) -> BoxFuture<'_, ()> { Box::pin(Publisher::drain(self)) }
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

struct HubCore {
    service: Arc<dyn DynService<RoleServer>>,
    publisher: Arc<dyn Publish>,
    notifier: broadcast::Sender<ServerNotification>,
    stopping: CancellationToken,
    requests: TaskTracker,
    subscriptions: Arc<Mutex<Subscriptions>>,
    drained: OnceCell<()>,
}

impl fmt::Debug for HubCore {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.debug_struct("HubCore").finish_non_exhaustive() }
}

impl HubCore {
    fn subscribe(&self, uri: &str) -> Result<Arc<DropGuard>, McpError> {
        let Subscriptions { tracker, resources } = &mut *self.subscriptions.lock();
        (!tracker.is_closed()).ok_or(McpError::Stopping)?;
        match resources.get(uri).and_then(Weak::upgrade) {
            Some(active) => Ok(active),
            None => {
                let subscription = self.publisher.subscribe(uri)?;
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
        filter: SubscriptionFilter,
        legacy: Option<Weak<Mutex<BTreeMap<String, Arc<DropGuard>>>>>,
        destination: T,
        send: impl Fn(T, ServerNotification) -> F + Send + 'static,
    ) -> impl Future<Output = ()> + Send + 'static
    where
        T: Send + 'static,
        F: Future<Output = Result<T, E>> + Send + 'static,
        E: core::error::Error + Send + 'static,
    {
        let resources = legacy.map_or_else(|| SubscriptionResources::Fixed(filter.resource_subscriptions.iter().flatten().cloned().collect()), SubscriptionResources::Legacy);
        let notifications = BroadcastStream::new(self.notifier.subscribe()).flat_map(move |received| {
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

    async fn drain(&self) {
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
                self.publisher.drain().await;
            })
            .await;
    }
}

#[derive(Debug)]
pub struct Hub<S> {
    service: Arc<S>,
    core: Arc<HubCore>,
}

impl<S> Hub<S>
where S: Publisher
{
    pub async fn new<X>(build: impl AsyncFnOnce(broadcast::Sender<ServerNotification>) -> Result<S, X>) -> Result<Arc<Self>, X> {
        let notifier = broadcast::Sender::new(64);
        Ok(Self::assemble(build(notifier.clone()).await?, notifier))
    }

    #[must_use]
    pub fn from_fn(build: impl FnOnce(broadcast::Sender<ServerNotification>) -> S) -> Arc<Self> {
        let notifier = broadcast::Sender::new(64);
        Self::assemble(build(notifier.clone()), notifier)
    }

    fn assemble(service: S, notifier: broadcast::Sender<ServerNotification>) -> Arc<Self> {
        let service = Arc::new(service);
        let core = Arc::new(HubCore {
            service: service.clone(),
            publisher: service.clone(),
            notifier,
            stopping: CancellationToken::new(),
            requests: TaskTracker::new(),
            subscriptions: Arc::default(),
            drained: OnceCell::new(),
        });
        Arc::new(Self { service, core })
    }

    #[must_use]
    pub fn service(&self) -> &S { &self.service }

    #[must_use]
    pub fn connection(&self) -> Connection { Connection::new(self.core.clone()) }

    // --- [TRANSPORTS]

    #[cfg(feature = "http")]
    pub fn http<M>(&self, bound: SocketAddr, sessions: Arc<M>, config: StreamableHttpServerConfig) -> StreamableHttpService<Connection, M>
    where M: SessionManager {
        let core = self.core.clone();
        StreamableHttpService::new(move || Ok(Connection::new(core.clone())), sessions, http_config(bound, config))
    }

    #[cfg(feature = "stdio")]
    pub async fn stdio(&self, stop: impl Future<Output = ()>) -> Result<(), StdioError> {
        let stopping = CancellationToken::new();
        let _stopping = stopping.drop_guard_ref();
        let mut serving = pin!(serve_stdio(self.connection(), stopping.clone()));
        let served = tokio::select! {
            biased;
            () = stop => {
                stopping.cancel();
                serving.await
            }
            served = &mut serving => served,
        };
        self.core.drain().await;
        served
    }

    // --- [SHUTDOWN]

    pub async fn drain(&self) { self.core.drain().await }
}

#[derive(Debug)]
pub struct Connection {
    hub: Arc<HubCore>,
    subscribed: Arc<Mutex<BTreeMap<String, Arc<DropGuard>>>>,
    relay: OnceLock<AbortOnDropHandle<()>>,
    tasks: Mutex<HashSet<String>>,
    session: Session,
}

impl Connection {
    fn new(hub: Arc<HubCore>) -> Self { Self { hub, subscribed: Arc::default(), relay: OnceLock::new(), tasks: Mutex::default(), session: Session::default() } }

    async fn serve(&self, method: Cow<'static, str>, target: Option<Target>, context: RequestContext<RoleServer>, owner: Option<&str>, request: ClientRequest) -> Result<ServerResult, ErrorData> {
        let requests = &self.hub.requests;
        let ticket = (!requests.is_closed()).then(|| requests.token()).filter(|_| !requests.is_closed());
        let mut measured = Instrumentation::start(method, target, &context);
        let admitted = async {
            ticket.as_ref().ok_or(McpError::Stopping)?;
            owner.filter(|&task| uses_legacy_lifecycle(&context) && !self.tasks.lock().contains(task)).map_or(Ok(()), |task| Err(McpError::Task { task: task.to_owned() }))?;
            self.hub.service.handle_request(request, context).await
        };

        let mut outcome = admitted.instrument(measured.call.span.clone()).await;
        let meta = outcome.as_mut().ok().and_then(|answer| match answer {
            ServerResult::InitializeResult(initialized) => {
                self.session.open(&initialized.protocol_version);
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
        let requests = &self.hub.requests;
        let ticket = (!requests.is_closed()).then(|| requests.token()).filter(|_| !requests.is_closed());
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
    (@owner) => { None };
    (@owner $owner:expr) => { Some($owner) };
    (@binding (), $result:ident) => { _ };
    (@binding $answer:ty, $result:ident) => { $result };
    (@answer (), $result:ident) => { () };
    (@answer $answer:ty, $result:ident) => { $result.into() };
    (@notifications $($method:ident($($notification:ident: $event:ty)?) $build:ident $wire:ident;)*) => {$(
        async fn $method(&self, $($notification: $event,)? context: NotificationContext<RoleServer>) {
            self.notify(ClientNotification::$wire(serve!(@build $build $wire, $($notification)?)), context).await;
        }
    )*};
    ($($method:ident($($request:ident: $params:ty)?) $build:ident $wire:ident -> $answer:tt = $name:expr $(, target $target:expr)? $(, owner $owner:expr)? => { $($variant:ident),+ };)*) => {$(
        async fn $method(&self, $($request: $params,)? context: RequestContext<RoleServer>) -> Result<$answer, ErrorData> {
            let (method, target, owner) = (Cow::from($name), serve!(@target $($target)?), serve!(@owner $($owner)?).map(str::to_owned));
            let wire = ClientRequest::$wire(serve!(@build $build $wire, $($request)?));
            match self.serve(method, target, context, owner.as_deref(), wire).await? {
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
        initialize(request: InitializeRequestParams) new InitializeRequest -> InitializeResult = InitializeResultMethod::VALUE => { InitializeResult };
        ping() unit PingRequest -> () = PingRequestMethod::VALUE => { EmptyResult };
        discover() unit DiscoverRequest -> DiscoverResult = DiscoverRequestMethod::VALUE => { DiscoverResult };

        list_tools(request: Option<PaginatedRequestParams>) optional ListToolsRequest -> ListToolsResult = ListToolsRequestMethod::VALUE => { ListToolsResult };
        call_tool(request: CallToolRequestParams) new CallToolRequest -> CallToolResponse = CallToolRequestMethod::VALUE,
            target Target::Tool(request.name.clone()) => { CallToolResult, CreateTaskResult, InputRequiredResult };

        list_prompts(request: Option<PaginatedRequestParams>) optional ListPromptsRequest -> ListPromptsResult = ListPromptsRequestMethod::VALUE => { ListPromptsResult };
        get_prompt(request: GetPromptRequestParams) new GetPromptRequest -> GetPromptResponse = GetPromptRequestMethod::VALUE,
            target Target::Prompt(request.name.clone()) => { GetPromptResult, InputRequiredResult };

        list_resources(request: Option<PaginatedRequestParams>) optional ListResourcesRequest -> ListResourcesResult = ListResourcesRequestMethod::VALUE => { ListResourcesResult };
        list_resource_templates(request: Option<PaginatedRequestParams>) optional ListResourceTemplatesRequest -> ListResourceTemplatesResult =
            ListResourceTemplatesRequestMethod::VALUE => { ListResourceTemplatesResult };
        read_resource(request: ReadResourceRequestParams) new ReadResourceRequest -> ReadResourceResponse = ReadResourceRequestMethod::VALUE,
            target Target::Resource(request.uri.clone()) => { ReadResourceResult, InputRequiredResult };
        read_resource_directory(request: ReadResourceDirectoryRequestParams) new ReadResourceDirectoryRequest -> ReadResourceDirectoryResult =
            ReadResourceDirectoryRequestMethod::VALUE => { ListResourcesResult };

        complete(request: CompleteRequestParams) new CompleteRequest -> CompleteResult = CompleteRequestMethod::VALUE => { CompleteResult };

        get_task(request: GetTaskParams) new GetTaskRequest -> GetTaskResult = GetTaskMethod::VALUE, owner request.task_id.as_str() => { GetTaskResult };
        update_task(request: UpdateTaskParams) new UpdateTaskRequest -> () = UpdateTaskMethod::VALUE, owner request.task_id.as_str() => { TaskAckResult, EmptyResult };
        cancel_task(request: CancelTaskParams) new CancelTaskRequest -> () = CancelTaskMethod::VALUE, owner request.task_id.as_str() => { TaskAckResult, EmptyResult };

        list_skills(request: Option<PaginatedRequestParams>) optional ListSkillsRequest -> ListSkillsResult = ListSkillsRequestMethod::VALUE => { ListSkillsResult };
        get_skill(request: GetSkillRequestParams) new GetSkillRequest -> GetSkillResult = GetSkillRequestMethod::VALUE => { GetSkillResult };

        on_custom_request(request: CustomRequest) raw CustomRequest -> CustomResult = request.method.clone() => { CustomResult };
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
            active || self.hub.publisher.accepts(uri).inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), uri, "subscription refused")).is_ok()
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
    let streams = cfg_select! {
        unix => {{
            let attached = |attachment| move |source| StdioError::Attachment { attachment, source };
            rasm_cli::stdio::detach().map_err(attached(Attachment::Terminal))?;
            rasm_cli::stdio::streams().map_err(attached(Attachment::Streams))?
        }}
        windows => rmcp::transport::stdio(),
    };
    match Box::pin(rmcp::ServiceExt::serve_with_ct(connection, streams, stopping)).await {
        Ok(running) => match running.waiting().await {
            Err(source) | Ok(QuitReason::JoinError(source)) => Err(StdioError::Serve { source }),
            Ok(_) => Ok(()),
        },
        Err(ServerInitializeError::Cancelled) => Ok(()),
        Err(source) => Err(StdioError::Initialize { source: Box::new(source) }),
    }
}
