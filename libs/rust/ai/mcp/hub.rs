use core::borrow::Borrow;
#[cfg(feature = "http")]
use core::net::{IpAddr, SocketAddr};
#[cfg(feature = "stdio")]
use core::pin::pin;
use std::borrow::Cow;
use std::collections::{BTreeMap, HashSet};
use std::error::Report;
use std::sync::nonpoison::Mutex;
use std::sync::{Arc, OnceLock, Weak};

use futures::{FutureExt as _, Stream, StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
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
    PromptListChangedNotification, ReadResourceDirectoryRequestMethod, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequestMethod, ReadResourceRequestParams,
    ReadResourceResponse, ReadResourceResult, ResourceListChangedNotification, ResourceUpdatedNotification, ResourceUpdatedNotificationParam, ServerNotification, SubscribeRequestMethod,
    SubscribeRequestParams, SubscriptionFilter, ToolListChangedNotification, UnsubscribeRequestMethod, UnsubscribeRequestParams, UpdateTaskMethod, UpdateTaskParams,
};
#[cfg(feature = "stdio")]
use rmcp::service::ServerInitializeError;
use rmcp::service::{NotificationContext, RequestContext, SubscriptionContext};
#[cfg(feature = "http")]
use rmcp::transport::streamable_http_server::SessionManager;
#[cfg(feature = "http")]
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{ErrorData, RoleServer, ServerHandler};
use serde_json::json;
use tokio::sync::{OnceCell, broadcast};
use tokio_stream::wrappers::BroadcastStream;
use tokio_stream::wrappers::errors::BroadcastStreamRecvError;
use tokio_util::sync::CancellationToken;
use tokio_util::task::{AbortOnDropHandle, TaskTracker};
use tracing::Instrument as _;

#[cfg(all(unix, feature = "stdio"))]
use crate::errors::Attachment;
#[cfg(feature = "stdio")]
use crate::errors::StdioError;
use crate::telemetry::{Instrumentation, Session, Target};
use crate::{HubService, McpError, uses_legacy_lifecycle};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct Hub<S> {
    service: S,
    notifier: broadcast::Sender<ServerNotification>,
    stopping: CancellationToken,
    requests: TaskTracker,
    subscriptions: Mutex<Subscriptions>,
    drained: OnceCell<()>,
}

#[derive(Debug, Default)]
struct Subscriptions {
    tracker: TaskTracker,
    resources: BTreeMap<String, Weak<AbortOnDropHandle<()>>>,
}

impl<S> Hub<S>
where S: HubService
{
    pub async fn new<X>(build: impl AsyncFnOnce(broadcast::Sender<ServerNotification>) -> Result<S, X>) -> Result<Arc<Self>, X> {
        let notifier = broadcast::Sender::new(64);
        let service = build(notifier.clone()).await?;
        Ok(Arc::new(Self { service, notifier, stopping: CancellationToken::new(), requests: TaskTracker::new(), subscriptions: Mutex::default(), drained: OnceCell::new() }))
    }

    pub const fn service(&self) -> &S { &self.service }

    #[must_use]
    pub fn connection(self: &Arc<Self>) -> Connection<S> {
        Connection { hub: self.clone(), subscribed: Arc::default(), accepted: Mutex::default(), relay: OnceLock::new(), tasks: Mutex::default(), session: Session::default() }
    }

    #[cfg(feature = "http")]
    pub fn http<M>(self: &Arc<Self>, bound: SocketAddr, sessions: Arc<M>, mut config: StreamableHttpServerConfig) -> StreamableHttpService<Connection<S>, M>
    where
        S: ServerHandler,
        M: SessionManager,
    {
        let endpoint = bound.ip().to_string();
        (!config.allowed_hosts.contains(&endpoint)).then(|| config.allowed_hosts.push(endpoint));
        let host_port = |host: &String| match host.parse::<Authority>() {
            Ok(authority) if authority.port_u16().is_some() => host.clone(),
            Ok(_) => format!("{host}:{}", bound.port()),
            Err(error) => {
                tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), host, "invalid origin authority");
                format!("{host}:{}", bound.port())
            }
        };
        let origin_authority = |host: &String| match host.parse::<IpAddr>() {
            Ok(ip) => SocketAddr::new(ip, bound.port()).to_string(),
            Err(_) => host_port(host),
        };
        let derived = config.allowed_origins.is_empty().then_some(&config.allowed_hosts).into_iter().flatten().map(origin_authority);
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
                Ok(running) => {
                    running.waiting().await.map_or_else(|error| tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(error), "service task failed"), drop);
                    Ok(())
                }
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

    fn subscribe(&self, uri: &str) -> Result<Arc<AbortOnDropHandle<()>>, McpError> {
        self.subscriptions.with_mut(|Subscriptions { tracker, resources }| {
            (!tracker.is_closed()).ok_or(McpError::Stopping)?;
            resources.get(uri).and_then(Weak::upgrade).filter(|held| !held.is_finished()).map_or_else(
                || {
                    let subscribed = self.stopping.clone().run_until_cancelled_owned(self.service.subscribe(uri)?).map(drop).instrument(tracing::info_span!(parent: None, "subscription", uri));
                    let held = Arc::new(AbortOnDropHandle::new(tracker.spawn(subscribed)));
                    resources.retain(|_, other| other.strong_count() > 0);
                    resources.insert(uri.to_owned(), Arc::downgrade(&held));
                    Ok(held)
                },
                Ok,
            )
        })
    }

    fn subscribe_all<'uri>(&self, uris: impl IntoIterator<Item = &'uri String>) -> BTreeMap<String, Arc<AbortOnDropHandle<()>>> {
        uris.into_iter()
            .filter_map(|uri| self.subscribe(uri).map(|held| (uri.clone(), held)).inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "subscription refused")).ok())
            .collect()
    }

    fn listen(&self, filter: SubscriptionFilter, held: impl Borrow<Mutex<BTreeMap<String, Arc<AbortOnDropHandle<()>>>>> + Send + 'static) -> impl Stream<Item = ServerNotification> + Send + 'static {
        BroadcastStream::new(self.notifier.subscribe()).flat_map(move |received| {
            let selected = match received {
                Ok(ServerNotification::ResourceUpdatedNotification(updated)) if held.borrow().lock().contains_key(&updated.params.uri) => Either::Left(Some(updated.into())),
                Ok(notification @ ServerNotification::ToolListChangedNotification(_)) if filter.tools_list_changed == Some(true) => Either::Left(Some(notification)),
                Ok(notification @ ServerNotification::PromptListChangedNotification(_)) if filter.prompts_list_changed == Some(true) => Either::Left(Some(notification)),
                Ok(notification @ ServerNotification::ResourceListChangedNotification(_)) if filter.resources_list_changed == Some(true) => Either::Left(Some(notification)),
                Ok(_) => Either::Left(None),
                Err(BroadcastStreamRecvError::Lagged(_)) => Either::Right(resync(&filter, Vec::from_iter(held.borrow().lock().keys().cloned()))),
            };
            stream::iter(selected.map_left(Option::into_iter))
        })
    }
}

#[derive(Debug)]
pub struct Connection<S> {
    hub: Arc<Hub<S>>,
    subscribed: Arc<Mutex<BTreeMap<String, Arc<AbortOnDropHandle<()>>>>>,
    accepted: Mutex<BTreeMap<String, Arc<AbortOnDropHandle<()>>>>,
    relay: OnceLock<AbortOnDropHandle<()>>,
    tasks: Mutex<HashSet<String>>,
    session: Session,
}

impl<S> Connection<S>
where S: ServerHandler + HubService
{
    async fn serve<R>(
        &self,
        method: Cow<'static, str>,
        target: Option<Target>,
        context: RequestContext<RoleServer>,
        answered: impl for<'answer> FnOnce(&'answer mut R, &mut Instrumentation) -> Option<&'answer mut Option<MetaObject>>,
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
                .and_then(|answer| answered(answer, &mut measured))
                .and_then(|meta| meta.get_or_insert_default().insert("io.modelcontextprotocol/serverInfo".to_owned(), json!(ServerHandler::get_info(&self.hub.service).server_info))),
        );
        measured.finish(result.as_ref().err());
        result
    }
}

macro_rules! serve {
    (@target) => { None };
    (@target $target:expr) => { Some($target) };
    (@answered) => { |answer, _| Some(&mut answer.meta) };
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
where S: ServerHandler + HubService
{
    serve! {
        ping() -> () = PingRequestMethod::VALUE, answered |(), _| None;
        discover() -> DiscoverResult = DiscoverRequestMethod::VALUE;
        complete(request: CompleteRequestParams) -> CompleteResult = CompleteRequestMethod::VALUE;
        get_prompt(request: GetPromptRequestParams) -> GetPromptResponse = GetPromptRequestMethod::VALUE, target Target::Prompt(request.name.clone()), answered |answer, _| match answer {
            GetPromptResponse::Complete(GetPromptResult { meta, .. }) | GetPromptResponse::InputRequired(InputRequiredResult { meta, .. }) => Some(meta),
            _ => None,
        };
        list_prompts(request: Option<PaginatedRequestParams>) -> ListPromptsResult = ListPromptsRequestMethod::VALUE;
        list_resources(request: Option<PaginatedRequestParams>) -> ListResourcesResult = ListResourcesRequestMethod::VALUE;
        list_resource_templates(request: Option<PaginatedRequestParams>) -> ListResourceTemplatesResult = ListResourceTemplatesRequestMethod::VALUE;
        read_resource(request: ReadResourceRequestParams) -> ReadResourceResponse = ReadResourceRequestMethod::VALUE, target Target::Resource(request.uri.clone()), answered |answer, _| match answer {
            ReadResourceResponse::Complete(ReadResourceResult { meta, .. }) | ReadResourceResponse::InputRequired(InputRequiredResult { meta, .. }) => Some(meta),
            _ => None,
        };
        list_tools(request: Option<PaginatedRequestParams>) -> ListToolsResult = ListToolsRequestMethod::VALUE;
        on_custom_request(request: CustomRequest) -> CustomResult = request.method.clone(), answered |_, _| None;
        get_task(request: GetTaskParams) -> GetTaskResult = GetTaskMethod::VALUE, owner request.task_id;
        update_task(request: UpdateTaskParams) -> () = UpdateTaskMethod::VALUE, answered |(), _| None, owner request.task_id;
        cancel_task(request: CancelTaskParams) -> () = CancelTaskMethod::VALUE, answered |(), _| None, owner request.task_id;
        list_skills(request: Option<PaginatedRequestParams>) -> ListSkillsResult = ListSkillsRequestMethod::VALUE;
        get_skill(request: GetSkillRequestParams) -> GetSkillResult = GetSkillRequestMethod::VALUE;
        read_resource_directory(request: ReadResourceDirectoryRequestParams) -> ReadResourceDirectoryResult = ReadResourceDirectoryRequestMethod::VALUE;
    }

    reuse ServerHandler::{get_info, supported_protocol_versions, get_tool} { &self.hub.service }

    async fn initialize(&self, request: InitializeRequestParams, context: RequestContext<RoleServer>) -> Result<InitializeResult, ErrorData> {
        self.serve::<InitializeResult>(
            InitializeResultMethod::VALUE.into(),
            None,
            context,
            |result, measured| {
                self.session.open(result);
                measured.version = Some(result.protocol_version.clone());
                None
            },
            async |admitted| self.hub.service.initialize(request, admitted).await,
        )
        .await
    }

    async fn call_tool(&self, request: CallToolRequestParams, context: RequestContext<RoleServer>) -> Result<CallToolResponse, ErrorData> {
        self.serve::<CallToolResponse>(
            CallToolRequestMethod::VALUE.into(),
            Some(Target::Tool(request.name.to_string())),
            context,
            |answer, measured| match answer {
                CallToolResponse::Complete(CallToolResult { meta, is_error, .. }) => {
                    measured.failed = *is_error == Some(true);
                    Some(meta)
                }
                CallToolResponse::InputRequired(InputRequiredResult { meta, .. }) => Some(meta),
                CallToolResponse::Task(CreateTaskResult { meta, task, .. }) => {
                    self.tasks.lock().insert(task.task_id.clone());
                    Some(meta)
                }
                _ => None,
            },
            async |admitted| self.hub.service.call_tool(request, admitted).await,
        )
        .await
    }

    async fn subscribe(&self, request: SubscribeRequestParams, context: RequestContext<RoleServer>) -> Result<(), ErrorData> {
        self.serve::<()>(
            SubscribeRequestMethod::VALUE.into(),
            Some(Target::Resource(request.uri.clone())),
            context,
            |(), _| None,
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
            |(), _| None,
            async |_| {
                drop(self.subscribed.with_mut(|uris| uris.remove(&request.uri)));
                Ok(())
            },
        )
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
        let admitted = self.hub.subscriptions.with_mut(|subscriptions| (!subscriptions.tracker.is_closed()).then(|| subscriptions.tracker.token()));
        let deliver = async |_admitted| {
            let held = self.hub.subscribe_all(context.accepted().resource_subscriptions.iter().flatten());
            self.accepted.with_mut(|accepted| accepted.retain(|uri, _| !held.contains_key(uri)));
            let notifications = self.hub.listen(context.accepted().clone(), Mutex::new(held));
            let send = notifications.map(Ok).try_for_each(|notification| context.sink().send(notification));
            tokio::select! {
                biased;
                () = self.hub.stopping.cancelled() => {}
                () = context.cancelled() => {}
                result = send => result.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "subscription closed")),
            }
        };
        futures::future::OptionFuture::from(admitted.map(deliver)).await;
        Ok(())
    }

    async fn on_initialized(&self, context: NotificationContext<RoleServer>) {
        let relay = |tracker: &TaskTracker| {
            let filter = SubscriptionFilter::builder().tools_list_changed().prompts_list_changed().resources_list_changed().build().supported_by(&ServerHandler::get_info(self).capabilities);
            let notifications = self.hub.listen(filter, self.subscribed.clone());
            let peer = context.peer.clone();
            let sent = async move { notifications.map(Ok).try_for_each(|notification| peer.send_notification(notification)).await };
            let sent = sent.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "connection closed"));
            AbortOnDropHandle::new(tracker.spawn(self.hub.stopping.clone().run_until_cancelled_owned(sent).map(drop)))
        };
        self.hub.subscriptions.with_mut(|subscriptions| {
            (!subscriptions.tracker.is_closed()).then(|| self.relay.get_or_init(|| relay(&subscriptions.tracker)));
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
