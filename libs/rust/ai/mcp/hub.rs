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
#[cfg(feature = "http")]
use http::uri::Authority;
use itertools::Either;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::model::{
    CallToolRequestMethod, CallToolRequestParams, CallToolResponse, CallToolResult, CancelTaskMethod, CancelTaskParams, CancelledNotificationParam, CompleteRequestMethod, CompleteRequestParams,
    CompleteResult, ConstString as _, CreateTaskResult, CustomNotification, CustomRequest, CustomResult, DiscoverRequestMethod, DiscoverResult, GetPromptRequestMethod, GetPromptRequestParams,
    GetPromptResponse, GetPromptResult, GetSkillRequestMethod, GetSkillRequestParams, GetSkillResult, GetTaskMethod, GetTaskParams, GetTaskResult, InitializeRequestParams, InitializeResult,
    InitializeResultMethod, InputRequiredResult, ListPromptsRequestMethod, ListPromptsResult, ListResourceTemplatesRequestMethod, ListResourceTemplatesResult, ListResourcesRequestMethod,
    ListResourcesResult, ListSkillsRequestMethod, ListSkillsResult, ListToolsRequestMethod, ListToolsResult, MetaObject, PaginatedRequestParams, PingRequestMethod, ProgressNotificationParam,
    PromptListChangedNotification, ProtocolVersion, ReadResourceDirectoryRequestMethod, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequestMethod,
    ReadResourceRequestParams, ReadResourceResponse, ReadResourceResult, ResourceListChangedNotification, ResourceUpdatedNotification, ResourceUpdatedNotificationParam, ServerNotification,
    SubscribeRequestMethod, SubscribeRequestParams, SubscriptionFilter, ToolListChangedNotification, UnsubscribeRequestMethod, UnsubscribeRequestParams, UpdateTaskMethod, UpdateTaskParams,
};
use rmcp::service::{NotificationContext, RequestContext, SubscriptionContext};
#[cfg(feature = "stdio")]
use rmcp::service::{QuitReason, ServerInitializeError};
#[cfg(feature = "http")]
use rmcp::transport::streamable_http_server::SessionManager;
#[cfg(feature = "http")]
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{ErrorData, RoleServer, ServerHandler, Service};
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
use crate::telemetry::{Instrumentation, Session, Target};

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Publisher: Service<RoleServer> {
    fn accepts(&self, _uri: &str) -> Result<(), McpError> { Ok(()) }

    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError>;

    fn drain(&self) -> impl Future<Output = ()> + Send { ready(()) }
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
pub struct Hub<S> {
    service: S,
    notifier: broadcast::Sender<ServerNotification>,
    stopping: CancellationToken,
    requests: TaskTracker,
    subscriptions: Arc<Mutex<Subscriptions>>,
    drained: OnceCell<()>,
}

impl<S> Hub<S>
where S: Publisher
{
    pub async fn new<X>(build: impl AsyncFnOnce(broadcast::Sender<ServerNotification>) -> Result<S, X>) -> Result<Arc<Self>, X> {
        let notifier = broadcast::Sender::new(64);
        let service = build(notifier.clone()).await?;
        Ok(Arc::new(Self { service, notifier, stopping: CancellationToken::new(), requests: TaskTracker::new(), subscriptions: Arc::default(), drained: OnceCell::new() }))
    }

    pub const fn service(&self) -> &S { &self.service }

    #[must_use]
    pub fn connection(self: &Arc<Self>) -> Connection<S> { Connection { hub: self.clone(), subscribed: Arc::default(), relay: OnceLock::new(), tasks: Mutex::default(), session: Session::default() } }

    // --- [TRANSPORTS]

    #[cfg(feature = "http")]
    pub fn http<M>(self: &Arc<Self>, bound: SocketAddr, sessions: Arc<M>, mut config: StreamableHttpServerConfig) -> StreamableHttpService<Connection<S>, M>
    where
        S: ServerHandler,
        M: SessionManager,
    {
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
        let hub = self.clone();
        StreamableHttpService::new(move || Ok(hub.connection()), sessions, config)
    }

    #[cfg(feature = "stdio")]
    pub async fn stdio(self: &Arc<Self>, stop: impl Future<Output = ()>) -> Result<(), StdioError>
    where S: ServerHandler {
        let streams = cfg_select! {
            unix => {{
                let attached = |attachment| move |source| StdioError::Attachment { attachment, source };
                rasm_cli::stdio::detach().map_err(attached(Attachment::Terminal))?;
                rasm_cli::stdio::streams().map_err(attached(Attachment::Streams))?
            }}
            windows => rmcp::transport::stdio(),
        };
        let stopping = CancellationToken::new();
        let _stopping = stopping.drop_guard_ref();
        let mut serving = pin!(async {
            match Box::pin(rmcp::ServiceExt::serve_with_ct(self.connection(), streams, stopping.clone())).await {
                Ok(running) => match running.waiting().await {
                    Err(source) | Ok(QuitReason::JoinError(source)) => Err(StdioError::Serve { source }),
                    Ok(_) => Ok(()),
                },
                Err(ServerInitializeError::Cancelled) => Ok(()),
                Err(source) => Err(StdioError::Initialize { source: Box::new(source) }),
            }
        });
        let served = tokio::select! {
            biased;
            () = stop => {
                stopping.cancel();
                serving.await
            }
            served = &mut serving => served,
        };
        self.drain().await;
        served
    }

    // --- [SUBSCRIPTIONS]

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

    // --- [SHUTDOWN]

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

#[derive(Debug)]
pub struct Connection<S> {
    hub: Arc<Hub<S>>,
    subscribed: Arc<Mutex<BTreeMap<String, Arc<DropGuard>>>>,
    relay: OnceLock<AbortOnDropHandle<()>>,
    tasks: Mutex<HashSet<String>>,
    session: Session,
}

impl<S> Connection<S>
where S: ServerHandler + Publisher
{
    async fn serve<R>(
        &self,
        method: Cow<'static, str>,
        target: Option<Target>,
        context: RequestContext<RoleServer>,
        answered: impl for<'answer> FnOnce(&Self, &'answer mut R, &mut Instrumentation) -> Option<&'answer mut Option<MetaObject>>,
        call: impl AsyncFnOnce(RequestContext<RoleServer>) -> Result<R, ErrorData>,
    ) -> Result<R, ErrorData> {
        let requests = &self.hub.requests;
        let ticket = (!requests.is_closed()).then(|| requests.token()).filter(|_| !requests.is_closed());
        let mut measured = Instrumentation::start(method, target, &context);
        let admitted = async {
            ticket.as_ref().ok_or(McpError::Stopping)?;
            call(context).await
        };

        let mut result = admitted.instrument(measured.call.span.clone()).await;
        drop(
            result
                .as_mut()
                .ok()
                .and_then(|answer| answered(self, answer, &mut measured))
                .and_then(|meta| meta.get_or_insert_default().insert("io.modelcontextprotocol/serverInfo".to_owned(), json!(ServerHandler::get_info(&self.hub.service).server_info))),
        );
        measured.finish(result)
    }
}

macro_rules! serve {
    (@notifications $($method:ident($($notification:ident: $event:ty)?);)*) => {$(
        fn $method(&self, $($notification: $event,)? context: NotificationContext<RoleServer>) -> impl Future<Output = ()> + Send + '_ {
            self.hub.service.$method($($notification,)? context)
        }
    )*};
    (@target) => { None };
    (@target $target:expr) => { Some($target) };
    (@answered) => { |_, answer, _| Some(&mut answer.meta) };
    (@answered $answered:expr) => { $answered };
    ($($method:ident($($request:ident: $params:ty)?) -> $answer:ty = $name:expr $(, target $target:expr)? $(, answered $answered:expr)? $(, owner $owner:ident . $task:ident)?;)*) => {$(
        async fn $method(&self, $($request: $params,)? context: RequestContext<RoleServer>) -> Result<$answer, ErrorData> {
            self.serve::<$answer>(Cow::from($name), serve!(@target $($target)?), context, serve!(@answered $($answered)?), async |context| {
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
where S: ServerHandler + Publisher
{
    reuse ServerHandler::{get_info, supported_protocol_versions, get_tool} { &self.hub.service }

    // --- [REQUESTS]

    serve! {
        initialize(request: InitializeRequestParams) -> InitializeResult = InitializeResultMethod::VALUE, answered |connection, result, measured| {
            connection.session.open(&result.protocol_version);
            measured.version = Some(result.protocol_version.clone());
            None
        };
        ping() -> () = PingRequestMethod::VALUE, answered |_, (), _| None;
        discover() -> DiscoverResult = DiscoverRequestMethod::VALUE;

        list_tools(request: Option<PaginatedRequestParams>) -> ListToolsResult = ListToolsRequestMethod::VALUE;
        call_tool(request: CallToolRequestParams) -> CallToolResponse = CallToolRequestMethod::VALUE, target Target::Tool(request.name.clone()), answered |connection, answer, measured| match answer {
            CallToolResponse::Complete(CallToolResult { meta, is_error, .. }) => {
                measured.failed = *is_error == Some(true);
                Some(meta)
            }
            CallToolResponse::InputRequired(InputRequiredResult { meta, .. }) => Some(meta),
            CallToolResponse::Task(CreateTaskResult { meta, task, .. }) => {
                measured.version.as_ref().is_none_or(ProtocolVersion::has_initialize).then(|| connection.tasks.lock().insert(task.task_id.clone()));
                Some(meta)
            }
            _ => None,
        };

        list_prompts(request: Option<PaginatedRequestParams>) -> ListPromptsResult = ListPromptsRequestMethod::VALUE;
        get_prompt(request: GetPromptRequestParams) -> GetPromptResponse = GetPromptRequestMethod::VALUE, target Target::Prompt(request.name.clone()), answered |_, answer, _| match answer {
            GetPromptResponse::Complete(GetPromptResult { meta, .. }) | GetPromptResponse::InputRequired(InputRequiredResult { meta, .. }) => Some(meta),
            _ => None,
        };

        list_resources(request: Option<PaginatedRequestParams>) -> ListResourcesResult = ListResourcesRequestMethod::VALUE;
        list_resource_templates(request: Option<PaginatedRequestParams>) -> ListResourceTemplatesResult = ListResourceTemplatesRequestMethod::VALUE;
        read_resource(request: ReadResourceRequestParams) -> ReadResourceResponse = ReadResourceRequestMethod::VALUE,
            target Target::Resource(request.uri.clone()), answered |_, answer, _| match answer {
            ReadResourceResponse::Complete(ReadResourceResult { meta, .. }) | ReadResourceResponse::InputRequired(InputRequiredResult { meta, .. }) => Some(meta),
            _ => None,
        };
        read_resource_directory(request: ReadResourceDirectoryRequestParams) -> ReadResourceDirectoryResult = ReadResourceDirectoryRequestMethod::VALUE;

        complete(request: CompleteRequestParams) -> CompleteResult = CompleteRequestMethod::VALUE;

        get_task(request: GetTaskParams) -> GetTaskResult = GetTaskMethod::VALUE, owner request.task_id;
        update_task(request: UpdateTaskParams) -> () = UpdateTaskMethod::VALUE, answered |_, (), _| None, owner request.task_id;
        cancel_task(request: CancelTaskParams) -> () = CancelTaskMethod::VALUE, answered |_, (), _| None, owner request.task_id;

        list_skills(request: Option<PaginatedRequestParams>) -> ListSkillsResult = ListSkillsRequestMethod::VALUE;
        get_skill(request: GetSkillRequestParams) -> GetSkillResult = GetSkillRequestMethod::VALUE;

        on_custom_request(request: CustomRequest) -> CustomResult = request.method.clone(), answered |_, _, _| None;
    }

    // --- [SUBSCRIPTIONS]

    async fn subscribe(&self, request: SubscribeRequestParams, context: RequestContext<RoleServer>) -> Result<(), ErrorData> {
        self.serve::<()>(
            SubscribeRequestMethod::VALUE.into(),
            Some(Target::Resource(request.uri.clone())),
            context,
            |_, (), _| None,
            async |_| {
                let subscribable = ServerHandler::get_info(self).capabilities.resources.and_then(|resources| resources.subscribe) == Some(true);
                subscribable.ok_or_else(ErrorData::method_not_found::<SubscribeRequestMethod>)?;
                let held = self.hub.subscribe(&request.uri)?;
                drop(self.subscribed.with_mut(|uris| uris.insert(request.uri, held)));
                Ok(())
            },
        )
        .await
    }

    async fn unsubscribe(&self, request: UnsubscribeRequestParams, context: RequestContext<RoleServer>) -> Result<(), ErrorData> {
        self.serve::<()>(
            UnsubscribeRequestMethod::VALUE.into(),
            Some(Target::Resource(request.uri.clone())),
            context,
            |_, (), _| None,
            async |_| {
                drop(self.subscribed.with_mut(|uris| uris.remove(&request.uri)));
                Ok(())
            },
        )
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
        self.hub.service.on_initialized(context).await;
    }

    serve! {
        @notifications
        on_cancelled(notification: CancelledNotificationParam);
        on_progress(notification: ProgressNotificationParam);
        on_roots_list_changed();
        on_custom_notification(notification: CustomNotification);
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
