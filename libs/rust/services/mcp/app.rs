use core::error::Error;
use core::future::ready;
use core::mem;
use core::num::NonZero;
use core::pin::pin;
use core::time::Duration;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use arc_swap::ArcSwapOption;
use derive_where::derive_where;
use futures::future::{self, BoxFuture, OptionFuture};
use futures::{FutureExt as _, StreamExt as _, TryFuture, TryFutureExt as _, stream};
use itertools::Itertools as _;
use moka::sync::Cache;
use rmcp::handler::server::prompt::PromptContext;
use rmcp::handler::server::router::prompt::PromptRouter;
use rmcp::handler::server::tool::ToolRouter;
use rmcp::model::{
    ArgumentInfo, CallToolRequestParams, CallToolResponse, CancelTaskParams, CompleteRequestMethod, CompleteRequestParams, CompleteResult, CompletionContext, CompletionInfo, Cursor,
    GetPromptRequestMethod, GetPromptRequestParams, GetPromptResponse, GetTaskParams, GetTaskResult, Implementation, ListPromptsResult, ListResourceTemplatesResult, ListResourcesResult,
    ListToolsResult, PaginatedRequestParams, PromptListChangedNotification, PromptReference, ProtocolVersion, ReadResourceRequestMethod, ReadResourceRequestParams, ReadResourceResponse,
    ReadResourceResult, Reference, ResourceListChangedNotification, ResourceTemplateReference, ResourceUpdatedNotification, ResourceUpdatedNotificationParam, ServerCapabilities, ServerConfig,
    ServerNotification, Tool, ToolListChangedNotification, UpdateTaskParams,
};
use rmcp::service::RequestContext;
use rmcp::task_manager::TaskManager;
use rmcp::{ErrorData, RoleServer, ServerHandler};
use tokio::sync::{broadcast, watch};
use tokio::time;
use tokio_util::sync::CancellationToken;
use tokio_util::task::{AbortOnDropHandle, TaskTracker};
use validated::Validated;

use self::resources::{ResourceRouter, Resources};
use self::tools::{Paused, Record};
use crate::error::internal;
use crate::{Handle, McpError, Row, Subscribe};

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Server: Clone + Send + Sync + 'static {
    type Error: Error + Send + Sync + From<McpError> + 'static = McpError;
    type State: Default + Send + Sync + 'static = ();

    fn serve(self, _: Routers<Self>, stopping: CancellationToken) -> impl Future<Output = Result<(), Self::Error>> + Send { stopping.cancelled_owned().map(Ok) }

    fn notices(&self, _: &watch::Sender<Self::State>) -> impl Future<Output = Vec<Row>> + Send { ready(Vec::new()) }
}

type Completer<A> = Box<dyn Fn(A, ArgumentInfo, Option<CompletionContext>) -> BoxFuture<'static, Result<Vec<String>, ErrorData>> + Send + Sync>;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Settings {
    pub instructions: Option<String> = None,
    pub page: NonZero<usize> = NonZero::new(1024).unwrap(),
    pub retention: Duration = Duration::from_hours(1),
    pub versions: &'static [ProtocolVersion] = ProtocolVersion::KNOWN_VERSIONS,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive_where(Debug, Default)]
pub struct CompletionRouter<A> {
    #[derive_where(skip(Debug))]
    prompts: BTreeMap<String, Completer<A>>,
}

impl<A> CompletionRouter<A>
where A: 'static
{
    #[must_use]
    pub fn prompt<Q>(mut self, name: impl Into<String>, complete: impl Fn(A, ArgumentInfo, Option<CompletionContext>) -> Q + Send + Sync + 'static) -> Self
    where Q: TryFuture<Ok = Vec<String>, Error: Into<ErrorData>> + Send + 'static {
        self.prompts.insert(name.into(), completer(complete));
        self
    }
}

#[derive_where(Clone, Debug)]
pub struct Routers<A> {
    notifier: broadcast::Sender<ServerNotification>,
    #[derive_where(skip(Debug))]
    tools: Arc<ArcSwapOption<ToolRouter<A>>>,
    #[derive_where(skip(Debug))]
    prompts: Arc<ArcSwapOption<PromptRouter<A>>>,
    #[derive_where(skip(Debug))]
    resources: Arc<ArcSwapOption<Resources<A>>>,
    #[derive_where(skip(Debug))]
    completions: Arc<ArcSwapOption<CompletionRouter<A>>>,
}

impl<A> Routers<A>
where A: Server
{
    pub fn tools(&self, mut router: ToolRouter<A>) -> Result<(), McpError> {
        router.map = mem::take(&mut router.map).into_values().map(tools::validated).collect::<Validated<_, _>>().ok().map_err(|errors| McpError::Declarations { errors })?;
        router.clear_notifier();
        let listed = router.list_all();
        if self.tools.swap(Some(Arc::new(router))).as_deref().map_or_default(ToolRouter::list_all) != listed {
            drop(self.notifier.send(ToolListChangedNotification::default().into()));
        }
        Ok(())
    }

    pub fn enable(&self, tool: &str) {
        let previous = self.tools.rcu(|held| {
            held.as_deref().cloned().map(|mut router| {
                router.enable_route(tool);
                Arc::new(router)
            })
        });
        if previous.as_deref().is_some_and(|router| router.is_disabled(tool)) {
            drop(self.notifier.send(ToolListChangedNotification::default().into()));
        }
    }

    pub fn disable(&self, tool: &str) {
        let previous = self.tools.rcu(|held| {
            held.as_deref().cloned().map(|mut router| {
                router.disable_route(tool.to_owned());
                Arc::new(router)
            })
        });
        if previous.as_deref().is_some_and(|router| router.has_route(tool)) {
            drop(self.notifier.send(ToolListChangedNotification::default().into()));
        }
    }

    pub fn prompts(&self, router: PromptRouter<A>) {
        let listed = router.list_all();
        if self.prompts.swap(Some(Arc::new(router))).as_deref().map_or_default(PromptRouter::list_all) != listed {
            drop(self.notifier.send(PromptListChangedNotification::default().into()));
        }
    }

    pub fn resources(&self, router: ResourceRouter<A>) -> Result<(), McpError> {
        self.resources.store(Some(Arc::new(Resources::try_from(router)?)));
        self.resources_list_changed();
        Ok(())
    }

    pub fn completions(&self, router: CompletionRouter<A>) -> Result<(), McpError> {
        let prompts = self.prompts.load();
        router
            .prompts
            .keys()
            .map(|prompt| prompts.as_deref().is_some_and(|declared| declared.has_route(prompt)).ok_or_else(|| McpError::Completion { prompt: prompt.clone() }))
            .collect::<Validated<(), _>>()
            .ok()
            .map_err(|errors| McpError::Declarations { errors })?;
        self.completions.store(Some(Arc::new(router)));
        Ok(())
    }

    pub fn resources_list_changed(&self) { drop(self.notifier.send(ResourceListChangedNotification::default().into())); }

    pub fn resource_updated(&self, uri: impl Into<String>) { drop(self.notifier.send(ResourceUpdatedNotification::new(ResourceUpdatedNotificationParam::new(uri.into())).into())); }
}

#[derive_where(Debug)]
pub struct Router<A>
where A: Server
{
    #[derive_where(skip)]
    app: A,
    info: ServerConfig,
    routers: Routers<A>,
    page: NonZero<usize>,
    retention: Duration,
    versions: &'static [ProtocolVersion],
    #[derive_where(skip)]
    paused: Arc<Mutex<Paused>>,
    #[derive_where(skip)]
    records: Cache<Handle, Record<A::State>>,
    _evicting: AbortOnDropHandle<()>,
    tracker: TaskTracker,
    halted: CancellationToken,
    #[derive_where(skip)]
    tasks: TaskManager,
}

impl<A> Router<A>
where A: Server
{
    pub async fn new(
        identity: Implementation,
        Settings { instructions, page, retention, versions }: Settings,
        notifier: broadcast::Sender<ServerNotification>,
        build: impl AsyncFnOnce(Routers<A>) -> Result<A, A::Error>,
    ) -> Result<Self, A::Error> {
        let routers = Routers { notifier, tools: Arc::default(), prompts: Arc::default(), resources: Arc::default(), completions: Arc::default() };
        let app = build(routers.clone()).await?;
        let (tools, resources) = (routers.tools.load().is_some(), routers.resources.load().is_some());
        let mut capabilities = ServerCapabilities::builder()
            .enable_completions()
            .enable_logging()
            .enable_prompts()
            .enable_prompts_list_changed()
            .enable_resources()
            .enable_resources_list_changed()
            .enable_resources_subscribe()
            .enable_tools()
            .enable_tool_list_changed();
        capabilities.completions = capabilities.completions.filter(|_| routers.completions.load().is_some() || resources);
        capabilities.tools = capabilities.tools.filter(|_| tools);
        capabilities.prompts = capabilities.prompts.filter(|_| routers.prompts.load().is_some());
        capabilities.resources = capabilities.resources.filter(|_| resources);
        let capabilities = if tools { capabilities.enable_tasks() } else { capabilities }.build();
        let info = instructions.into_iter().fold(ServerConfig::new(capabilities).with_server_info(identity), ServerConfig::with_instructions);
        let (records, tracker, halted) = (Cache::builder().time_to_idle(retention).build(), TaskTracker::new(), CancellationToken::new());
        let maintained = records.clone();
        let evicting = AbortOnDropHandle::new(tokio::spawn(stream::repeat(retention).then(time::sleep).map(move |()| maintained.run_pending_tasks()).collect::<()>()));
        Ok(Self { app, info, routers, page, retention, versions, paused: Arc::default(), records, _evicting: evicting, tracker, halted, tasks: TaskManager::default() })
    }

    pub fn serve(&self, stopping: CancellationToken) -> impl Future<Output = Result<(), A::Error>> + Send {
        let (tracker, halted, paused) = (self.tracker.clone(), self.halted.clone(), Arc::clone(&self.paused));
        let served = self.app.clone().serve(self.routers.clone(), stopping.clone());
        let drained = async move {
            stopping.cancelled().await;
            halted.cancel();
            drop(paused.with_mut(mem::take));
            tracker.close();
            tracker.wait().await;
        };
        async move {
            match future::select(pin!(served), pin!(drained)).await {
                future::Either::Left((Err(error), _)) => Err(error),
                future::Either::Left((Ok(()), drained)) => drained.map(Ok).await,
                future::Either::Right(((), served)) => served.await,
            }
        }
    }
}

impl<A> ServerHandler for Router<A>
where A: Server
{
    fn get_info(&self) -> ServerConfig { self.info.clone() }

    fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> { Cow::Borrowed(self.versions) }

    async fn complete(&self, request: CompleteRequestParams, _: RequestContext<RoleServer>) -> Result<CompleteResult, ErrorData> {
        self.info.capabilities.completions.is_some().ok_or_else(ErrorData::method_not_found::<CompleteRequestMethod>)?;
        let (completions, resources) = (self.routers.completions.load_full(), self.routers.resources.load_full());
        let completer = match &request.r#ref {
            Reference::Prompt(PromptReference { name, .. }) => completions.as_deref().and_then(|router| router.prompts.get(name)),
            Reference::Resource(ResourceTemplateReference { uri, .. }) => resources.as_deref().and_then(|resources| {
                resources.templates.binary_search_by(|(template, _)| template.uri_template.as_str().cmp(uri)).ok().and_then(|index| resources.templates.get(index)).map(|(_, complete)| complete)
            }),
            _ => None,
        };
        let values = OptionFuture::from(completer.map(|complete| complete(self.app.clone(), request.argument, request.context))).await.transpose()?.unwrap_or_default();
        let total = values.len();
        CompletionInfo::with_pagination(values.into_iter().take(CompletionInfo::MAX_VALUES).collect(), u32::try_from(total).ok(), total > CompletionInfo::MAX_VALUES)
            .map(CompleteResult::new)
            .map_err(|message| ErrorData::internal_error(message, None))
    }

    fn get_tool(&self, name: &str) -> Option<Tool> { self.routers.tools.load().as_deref().and_then(|router| router.get(name)).cloned() }

    async fn call_tool(&self, request: CallToolRequestParams, context: RequestContext<RoleServer>) -> Result<CallToolResponse, ErrorData> { tools::call(self, request, context).await }

    fn list_tools(&self, request: Option<PaginatedRequestParams>, _: RequestContext<RoleServer>) -> impl Future<Output = Result<ListToolsResult, ErrorData>> + Send {
        let router = self.routers.tools.load();
        let tools = router.as_deref().into_iter().flat_map(|router| router.map.keys().filter_map(|name| router.get(name)));
        let (tools, next_cursor) = paged(tools, request.and_then(|params| params.cursor).as_deref(), self.page, |tool| &tool.name);
        ready(Ok(ListToolsResult { next_cursor, ..ListToolsResult::with_all_items(tools) }))
    }

    async fn get_prompt(&self, request: GetPromptRequestParams, context: RequestContext<RoleServer>) -> Result<GetPromptResponse, ErrorData> {
        let prompts = self.routers.prompts.load_full().ok_or_else(ErrorData::method_not_found::<GetPromptRequestMethod>)?;
        prompts.get_prompt(PromptContext::new(&self.app, request.name, request.arguments, context)).await
    }

    fn list_prompts(&self, request: Option<PaginatedRequestParams>, _: RequestContext<RoleServer>) -> impl Future<Output = Result<ListPromptsResult, ErrorData>> + Send {
        let router = self.routers.prompts.load();
        let prompts = router.as_deref().into_iter().flat_map(|router| router.map.values().map(|route| &route.attr));
        let (prompts, next_cursor) = paged(prompts, request.and_then(|params| params.cursor).as_deref(), self.page, |prompt| &prompt.name);
        ready(Ok(ListPromptsResult { next_cursor, ..ListPromptsResult::with_all_items(prompts) }))
    }

    async fn list_resources(&self, request: Option<PaginatedRequestParams>, _: RequestContext<RoleServer>) -> Result<ListResourcesResult, ErrorData> {
        let (registered, after) = (self.routers.resources.load_full(), request.and_then(|params| params.cursor));
        let limit = self.page.saturating_add(1);
        let listed =
            future::join_all(registered.iter().flat_map(|resources| &resources.lists).map(|list| list(self.app.clone(), after.clone(), limit))).await.into_iter().collect::<Validated<Vec<_>, _>>();
        let listed = listed.ok().map_err(|errors| serde_json::to_value(&errors).map_or_else(internal, |data| ErrorData { data: Some(data), ..errors.first().clone() }))?;
        let declared = registered.as_deref().into_iter().flat_map(|resources| resources.declared.iter().map(|(resource, _)| resource));
        let rows = declared.chain(listed.iter().flatten()).unique_by(|resource| resource.uri.as_str());
        let (resources, next_cursor) = paged(rows, after.as_deref(), self.page, |resource| &resource.uri);
        Ok(ListResourcesResult { next_cursor, ..ListResourcesResult::with_all_items(resources) })
    }

    fn list_resource_templates(&self, request: Option<PaginatedRequestParams>, _: RequestContext<RoleServer>) -> impl Future<Output = Result<ListResourceTemplatesResult, ErrorData>> + Send {
        let registered = self.routers.resources.load();
        let templates = registered.as_deref().into_iter().flat_map(|resources| resources.templates.iter().map(|(template, _)| template));
        let (templates, next_cursor) = paged(templates, request.and_then(|params| params.cursor).as_deref(), self.page, |template| &template.uri_template);
        ready(Ok(ListResourceTemplatesResult { next_cursor, ..ListResourceTemplatesResult::with_all_items(templates) }))
    }

    async fn read_resource(&self, request: ReadResourceRequestParams, _: RequestContext<RoleServer>) -> Result<ReadResourceResponse, ErrorData> {
        let resources = self.routers.resources.load_full().ok_or_else(ErrorData::method_not_found::<ReadResourceRequestMethod>)?;
        let reading = resources.routed(&request.uri).and_then(|(route, variables)| (route.read)(self.app.clone(), request.uri, variables))?;
        Ok(ReadResourceResult::new(reading.await?).into())
    }

    fn get_task(&self, request: GetTaskParams, _: RequestContext<RoleServer>) -> impl Future<Output = Result<GetTaskResult, ErrorData>> + Send {
        ready(self.tasks.get_task(&request.task_id).map(GetTaskResult::new))
    }

    fn update_task(&self, request: UpdateTaskParams, _: RequestContext<RoleServer>) -> impl Future<Output = Result<(), ErrorData>> + Send {
        ready(self.tasks.update_task(&request.task_id, request.input_responses))
    }

    fn cancel_task(&self, request: CancelTaskParams, _: RequestContext<RoleServer>) -> impl Future<Output = Result<(), ErrorData>> + Send { ready(self.tasks.cancel_task(&request.task_id)) }
}

impl<A> Subscribe for Router<A>
where A: Server
{
    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError> {
        let resources = self.routers.resources.load_full().ok_or_else(|| McpError::ResourceNotFound { uri: uri.to_owned() })?;
        let subscribing = resources.routed(uri).and_then(|(route, variables)| (route.subscribe)(self.app.clone(), uri.to_owned(), variables))?;
        let (routers, uri) = (self.routers.clone(), uri.to_owned());
        Ok(subscribing.map(move |()| routers.resource_updated(&uri)).collect())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn completer<A, Q>(complete: impl Fn(A, ArgumentInfo, Option<CompletionContext>) -> Q + Send + Sync + 'static) -> Completer<A>
where Q: TryFuture<Ok = Vec<String>, Error: Into<ErrorData>> + Send + 'static {
    Box::new(move |app, argument, context| complete(app, argument, context).map_err(Into::into).boxed())
}

fn paged<'rows, T>(rows: impl IntoIterator<Item = &'rows T>, cursor: Option<&str>, page: NonZero<usize>, key: impl Fn(&T) -> &str) -> (Vec<T>, Option<Cursor>)
where T: Clone + 'rows {
    let mut rows = rows.into_iter().filter(|row| cursor.is_none_or(|cursor| key(row) > cursor)).k_smallest_by(page.get().saturating_add(1), |left, right| key(left).cmp(key(right))).peekable();
    let kept = rows.by_ref().take(page.get()).cloned().collect_vec();
    let next_cursor = rows.peek().and_then(|_| kept.last()).map(|row| key(row).to_owned());
    (kept, next_cursor)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) mod resources;
pub(crate) mod tools;
