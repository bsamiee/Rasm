use core::future::ready;
use core::num::NonZero;
use core::str::Utf8Error;
use core::time::Duration;
use core::{fmt, iter, mem};
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::error::Report;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use arc_swap::ArcSwapOption;
use derive_where::derive_where;
use futures::future::{self, BoxFuture, OptionFuture};
use futures::{FutureExt as _, StreamExt as _, TryFuture, TryFutureExt as _};
use itertools::{Either, Itertools as _};
use jsonschema::ValidationError;
use jsonschema::paths::Location;
use nonempty_collections::NEVec;
use rmcp::handler::server::prompt::PromptContext;
use rmcp::handler::server::router::prompt::PromptRouter;
use rmcp::handler::server::tool::ToolRouter;
use rmcp::model::{
    ArgumentInfo, CacheScope, CallToolRequestParams, CallToolResponse, CancelTaskParams,
    CompleteRequestMethod, CompleteRequestParams, CompleteResult, CompletionContext,
    CompletionInfo, ConstString as _, Cursor, ElicitationAction, ErrorCode, GetPromptRequestMethod,
    GetPromptRequestParams, GetPromptResponse, GetTaskParams, GetTaskResult, Implementation,
    ListPromptsResult, ListResourceTemplatesRequestMethod, ListResourceTemplatesResult,
    ListResourcesResult, ListToolsResult, PaginatedRequestParams, PromptListChangedNotification,
    PromptReference, ProtocolVersion, ReadResourceRequestMethod, ReadResourceRequestParams,
    ReadResourceResponse, ReadResourceResult, Reference, ResourceListChangedNotification,
    ResourceTemplateReference, ResourceUpdatedNotification, ResourceUpdatedNotificationParam,
    ServerCapabilities, ServerCapabilitiesBuilder, ServerConfig, ServerNotification, Tool,
    ToolListChangedNotification, UpdateTaskParams,
};
use rmcp::service::RequestContext;
use rmcp::task_manager::TaskManager;
use rmcp::{ErrorData, RoleServer, ServerHandler, ServiceError};
use serde::Serialize;
use serde::de::value;
use serde_json::Value;
use tokio::sync::broadcast;
use tokio_util::task::{AbortOnDropHandle, TaskTracker};
use validated::Validated;

use self::resources::{ResourceRouter, Resources};
use self::tools::{ToolCall, Violation};
use crate::error::fail;
use crate::{Hub, HubService, McpError, Next, Remedy, ToolError};

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Server: Clone + Send + Sync + 'static {
    type Error = McpError;

    fn drain(&self) -> impl Future<Output = ()> + Send {
        ready(())
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const REQUEST_STATE: &str = "requestState";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Settings {
    pub instructions: Option<String> = None,
    pub page: NonZero<usize> = NonZero::new(1024).unwrap(),
    pub retention: Duration = Duration::from_hours(1),
    pub task_after: Option<Duration> = None,
    pub versions: &'static [ProtocolVersion] = ProtocolVersion::KNOWN_VERSIONS,
    pub always_load: bool = false,
    pub cache_ttl: Option<Duration> = None,
    pub cache_scope: Option<CacheScope> = None,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum DeclarationError {
    #[error("resource {pattern} unroutable")]
    Route {
        pattern: String,
        source: matchit::InsertError,
    },
    #[error(
        "resource template {template} expression {{{expression}}} unroutable, routable: {{x}}, {{/x}}, {{.x}}, {{?x}}, {{&x}}, final {{+x}}"
    )]
    Template {
        template: String,
        expression: String,
    },
    #[error("tool {tool} name invalid")]
    ToolName { tool: Cow<'static, str> },
    #[error("tool {tool} input schema uncompilable")]
    Schema {
        tool: Cow<'static, str>,
        source: ValidationError<'static>,
    },
    #[error("tool {tool} input schema properties malformed")]
    Properties {
        tool: Cow<'static, str>,
        source: serde_path_to_error::Error<serde_json::Error>,
    },
    #[error("completion prompt {prompt} undeclared")]
    Completion { prompt: String },
}

#[derive(Debug, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
pub enum RouterError {
    #[error("{} declarations refused{}", errors.len(), fmt::from_fn(|formatter| errors.iter().try_for_each(|error| write!(formatter, "\n  {}", Report::new(error)))))]
    Declarations {
        #[serde(skip)]
        errors: NEVec<DeclarationError>,
    },
    #[error("tool {tool} not found, nearest {}", nearest.iter().format(", "))]
    ToolNotFound {
        tool: Cow<'static, str>,
        nearest: Vec<Cow<'static, str>>,
    },
    #[error("{tool} arguments refused{}", fmt::from_fn(|formatter| {
        violations.iter().try_for_each(|(at, violation)| write!(formatter, "\n  {}", iter::chain(Some(at).filter(|at| !at.is_empty()).map(Either::Left), [Either::Right(violation)]).format(": ")))
    }))]
    Arguments {
        tool: Cow<'static, str>,
        #[serde(skip)]
        violations: NEVec<(Location, Violation)>,
    },
    #[error("resource {uri} variable not UTF-8")]
    Encoding {
        uri: String,
        #[serde(skip)]
        source: Utf8Error,
    },
    #[error("resource {uri} variables break template")]
    Variables {
        uri: String,
        #[serde(skip)]
        source: serde_path_to_error::Error<value::Error>,
    },
    #[error("{REQUEST_STATE} matches no paused call")]
    RequestState,
    #[error("elicitation {}", match action {
        ElicitationAction::Accept => "accepted empty",
        ElicitationAction::Decline => "declined",
        _ => "cancelled",
    })]
    Elicitation { action: ElicitationAction },
    #[error("client elicitation unsupported")]
    Unsupported,
    #[error("elicitation abandoned")]
    Abandoned,
    #[error("elicitation form schema invalid")]
    Form {
        #[serde(skip)]
        source: serde_json::Error,
    },
    #[error("elicitation answer breaks form")]
    Answer {
        data: Value,
        #[serde(skip)]
        source: serde_path_to_error::Error<serde_json::Error>,
    },
    #[error("elicitation undelivered")]
    Service {
        #[serde(skip)]
        source: ServiceError,
    },
}

impl Remedy for RouterError {
    fn next(&self) -> Option<Next> {
        match self {
            Self::Variables { .. } => Some(Next::Method(ListResourceTemplatesRequestMethod::VALUE)),
            Self::RequestState => Some(Next::Without(REQUEST_STATE)),
            Self::Declarations { .. }
            | Self::ToolNotFound { .. }
            | Self::Encoding { .. }
            | Self::Elicitation {
                action: ElicitationAction::Decline,
            }
            | Self::Unsupported
            | Self::Form { .. } => None,
            Self::Arguments { .. }
            | Self::Elicitation { .. }
            | Self::Abandoned
            | Self::Answer { .. }
            | Self::Service { .. } => Some(Next::Retry),
        }
    }

    fn code(&self) -> ErrorCode {
        match self {
            Self::ToolNotFound { .. }
            | Self::Arguments { .. }
            | Self::Encoding { .. }
            | Self::Variables { .. }
            | Self::RequestState => ErrorCode::INVALID_PARAMS,
            Self::Declarations { .. }
            | Self::Elicitation { .. }
            | Self::Unsupported
            | Self::Abandoned
            | Self::Form { .. }
            | Self::Answer { .. }
            | Self::Service { .. } => ErrorCode::INTERNAL_ERROR,
        }
    }
}

impl From<RouterError> for ErrorData {
    fn from(value: RouterError) -> Self {
        ToolError(value).into()
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive_where(Debug, Default)]
pub struct CompletionRouter<A> {
    #[derive_where(skip(Debug))]
    prompts: BTreeMap<
        String,
        Box<
            dyn Fn(
                    A,
                    ArgumentInfo,
                    Option<CompletionContext>,
                ) -> BoxFuture<'static, Result<Vec<String>, ErrorData>>
                + Send
                + Sync,
        >,
    >,
}

impl<A> CompletionRouter<A>
where
    A: 'static,
{
    #[must_use]
    pub fn prompt<Q>(
        mut self,
        name: String,
        complete: impl Fn(A, ArgumentInfo, Option<CompletionContext>) -> Q + Send + Sync + 'static,
    ) -> Self
    where
        Q: TryFuture<Ok = Vec<String>, Error: Into<ErrorData>> + Send + 'static,
    {
        self.prompts.insert(name, box_completer(complete));
        self
    }
}

#[derive_where(Clone, Debug)]
pub struct Routers<A> {
    notifier: broadcast::Sender<ServerNotification>,
    tracker: TaskTracker,
    always_load: bool,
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
where
    A: Server,
{
    pub fn tools(&self, mut router: ToolRouter<A>) -> Result<(), RouterError> {
        let compiled = mem::take(&mut router.map).into_values().map(|mut route| {
            drop(self.always_load.then(|| {
                route
                    .attr
                    .meta
                    .get_or_insert_default()
                    .insert("anthropic/alwaysLoad".to_owned(), true.into())
            }));
            tools::compile(route)
        });
        router.map = compiled
            .collect::<Validated<_, _>>()
            .ok()
            .map_err(|errors| RouterError::Declarations { errors })?;
        router.clear_notifier();
        let listed = router.list_all();
        let previous = self
            .tools
            .swap(Some(Arc::new(router)))
            .as_deref()
            .map_or_default(ToolRouter::list_all);
        _ = (previous != listed).then(|| {
            self.notifier
                .send(ToolListChangedNotification::default().into())
                .ok()
        });
        Ok(())
    }

    pub fn enable(&self, tool: &str) {
        self.edit_tools(tool, true);
    }

    pub fn disable(&self, tool: &str) {
        self.edit_tools(tool, false);
    }

    pub fn prompts(&self, router: PromptRouter<A>) {
        let listed = router.list_all();
        let previous = self
            .prompts
            .swap(Some(Arc::new(router)))
            .as_deref()
            .map_or_default(PromptRouter::list_all);
        _ = (previous != listed).then(|| {
            self.notifier
                .send(PromptListChangedNotification::default().into())
                .ok()
        });
    }

    pub fn resources(&self, router: ResourceRouter<A>) -> Result<(), RouterError> {
        self.resources
            .store(Some(Arc::new(Resources::try_from(router)?)));
        self.notify_resource_list_changed();
        Ok(())
    }

    pub fn completions(&self, router: CompletionRouter<A>) -> Result<(), RouterError> {
        let prompts = self.prompts.load();
        router
            .prompts
            .keys()
            .map(|prompt| {
                prompts
                    .as_deref()
                    .is_some_and(|declared| declared.has_route(prompt))
                    .ok_or_else(|| DeclarationError::Completion {
                        prompt: prompt.clone(),
                    })
            })
            .collect::<Validated<(), _>>()
            .ok()
            .map_err(|errors| RouterError::Declarations { errors })?;
        self.completions.store(Some(Arc::new(router)));
        Ok(())
    }

    pub fn notify_resource_list_changed(&self) {
        drop(
            self.notifier
                .send(ResourceListChangedNotification::default().into()),
        );
    }

    pub fn notify_resource_updated(&self, uri: String) {
        drop(self.notifier.send(
            ResourceUpdatedNotification::new(ResourceUpdatedNotificationParam::new(uri)).into(),
        ));
    }

    #[must_use]
    pub fn tracker(&self) -> TaskTracker {
        self.tracker.clone()
    }

    fn edit_tools(&self, tool: &str, enabled: bool) {
        let previous = self.tools.rcu(|held| {
            held.as_deref().cloned().map(|mut router| {
                if enabled {
                    router.enable_route(tool)
                } else {
                    router.disable_route(tool.to_owned())
                };
                Arc::new(router)
            })
        });
        _ = previous
            .is_some_and(|held| held.map.contains_key(tool) && held.has_route(tool) != enabled)
            .then(|| {
                self.notifier
                    .send(ToolListChangedNotification::default().into())
                    .ok()
            });
    }
}

#[derive_where(Debug)]
pub struct Router<A> {
    #[derive_where(skip)]
    app: A,
    info: ServerConfig,
    routers: Routers<A>,
    page: NonZero<usize>,
    retention: Duration,
    task_after: Option<Duration>,
    versions: &'static [ProtocolVersion],
    ttl_ms: Option<u64>,
    cache_scope: Option<CacheScope>,
    #[derive_where(skip)]
    paused: Arc<Mutex<BTreeMap<String, (ToolCall, AbortOnDropHandle<()>)>>>,
    #[derive_where(skip)]
    tasks: TaskManager,
}

impl<A> Router<A>
where
    A: Server,
{
    pub async fn new(
        identity: Implementation,
        Settings {
            instructions,
            page,
            retention,
            task_after,
            versions,
            always_load,
            cache_ttl,
            cache_scope,
        }: Settings,
        notifier: broadcast::Sender<ServerNotification>,
        build: impl AsyncFnOnce(Routers<A>) -> Result<A, A::Error>,
    ) -> Result<Self, A::Error> {
        let routers = Routers {
            notifier,
            tracker: TaskTracker::new(),
            always_load,
            tools: Arc::default(),
            prompts: Arc::default(),
            resources: Arc::default(),
            completions: Arc::default(),
        };
        let app = build(routers.clone()).await?;
        let tools = routers.tools.load().is_some();
        let resources = routers.resources.load().is_some();
        let enabled = ServerCapabilities::builder()
            .enable_completions()
            .enable_prompts()
            .enable_prompts_list_changed()
            .enable_resources()
            .enable_resources_list_changed()
            .enable_resources_subscribe()
            .enable_tools()
            .enable_tool_list_changed()
            .enable_tasks();
        let served = ServerCapabilitiesBuilder {
            completions: enabled
                .completions
                .filter(|_| resources || routers.completions.load().is_some()),
            prompts: enabled.prompts.filter(|_| routers.prompts.load().is_some()),
            resources: enabled.resources.filter(|_| resources),
            tools: enabled.tools.filter(|_| tools),
            extensions: enabled.extensions.filter(|_| tools && task_after.is_some()),
            ..enabled
        };
        let info = instructions.into_iter().fold(
            ServerConfig::new(served.build()).with_server_info(identity),
            ServerConfig::with_instructions,
        );
        let ttl_ms = cache_ttl.map(|ttl| ttl.as_millis().saturating_cast());
        Ok(Self {
            app,
            info,
            routers,
            page,
            retention,
            task_after,
            versions,
            ttl_ms,
            cache_scope,
            paused: Arc::default(),
            tasks: TaskManager::default(),
        })
    }

    fn paginate<'rows, T>(
        &self,
        rows: impl IntoIterator<Item = &'rows T>,
        cursor: Option<&str>,
        key: impl Fn(&T) -> &str,
    ) -> (Vec<T>, Option<Cursor>)
    where
        T: Clone + 'rows,
    {
        let size = self.page.get();
        let after = rows
            .into_iter()
            .filter(|row| cursor.is_none_or(|cursor| key(row) > cursor));
        let ranked = after
            .k_smallest_by(size.saturating_add(1), |left, right| {
                key(left).cmp(key(right))
            })
            .collect_vec();
        let next_cursor = ranked
            .get(size)
            .and_then(|_| ranked.get(size - 1))
            .map(|row| key(row).to_owned());
        (
            ranked.into_iter().take(size).cloned().collect(),
            next_cursor,
        )
    }
}

impl<A> ServerHandler for Router<A>
where
    A: Server,
{
    fn get_info(&self) -> ServerConfig {
        self.info.clone()
    }

    fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> {
        Cow::Borrowed(self.versions)
    }

    async fn complete(
        &self,
        request: CompleteRequestParams,
        _: RequestContext<RoleServer>,
    ) -> Result<CompleteResult, ErrorData> {
        self.info
            .capabilities
            .completions
            .is_some()
            .ok_or_else(ErrorData::method_not_found::<CompleteRequestMethod>)?;
        let completions = self.routers.completions.load_full();
        let resources = self.routers.resources.load_full();
        let completer = match &request.r#ref {
            Reference::Prompt(PromptReference { name, .. }) => completions
                .as_deref()
                .and_then(|router| router.prompts.get(name)),
            Reference::Resource(ResourceTemplateReference { uri, .. }) => resources
                .as_deref()
                .and_then(|resources| resources.templates.get(uri))
                .map(|(_, complete)| complete),
            _ => None,
        };
        let values = OptionFuture::from(
            completer.map(|complete| complete(self.app.clone(), request.argument, request.context)),
        )
        .await
        .transpose()?
        .unwrap_or_default();
        let total = values.len();
        CompletionInfo::with_pagination(
            values
                .into_iter()
                .take(CompletionInfo::MAX_VALUES)
                .collect(),
            u32::try_from(total).ok(),
            total > CompletionInfo::MAX_VALUES,
        )
        .map(CompleteResult::new)
        .map_err(|message| ErrorData::internal_error(message, None))
    }

    fn get_tool(&self, name: &str) -> Option<Tool> {
        self.routers
            .tools
            .load()
            .as_deref()
            .and_then(|router| router.get(name))
            .cloned()
    }

    async fn call_tool(
        &self,
        request: CallToolRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResponse, ErrorData> {
        tools::call(self, request, context).await
    }

    fn list_tools(
        &self,
        request: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> impl Future<Output = Result<ListToolsResult, ErrorData>> + Send {
        let registered = self.routers.tools.load();
        let listed = registered
            .iter()
            .flat_map(|router| router.map.keys().filter_map(|name| router.get(name)));
        let (tools, next_cursor) = self.paginate(
            listed,
            request.and_then(|params| params.cursor).as_deref(),
            |tool| &tool.name,
        );
        ready(Ok(ListToolsResult {
            next_cursor,
            ttl_ms: self.ttl_ms,
            cache_scope: self.cache_scope,
            ..ListToolsResult::with_all_items(tools)
        }))
    }

    async fn get_prompt(
        &self,
        request: GetPromptRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<GetPromptResponse, ErrorData> {
        let prompts = self
            .routers
            .prompts
            .load_full()
            .ok_or_else(ErrorData::method_not_found::<GetPromptRequestMethod>)?;
        prompts
            .get_prompt(PromptContext::new(
                &self.app,
                request.name,
                request.arguments,
                context,
            ))
            .await
    }

    fn list_prompts(
        &self,
        request: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> impl Future<Output = Result<ListPromptsResult, ErrorData>> + Send {
        let registered = self.routers.prompts.load();
        let listed = registered
            .iter()
            .flat_map(|router| router.map.values().map(|route| &route.attr));
        let (prompts, next_cursor) = self.paginate(
            listed,
            request.and_then(|params| params.cursor).as_deref(),
            |prompt| &prompt.name,
        );
        ready(Ok(ListPromptsResult {
            next_cursor,
            ttl_ms: self.ttl_ms,
            cache_scope: self.cache_scope,
            ..ListPromptsResult::with_all_items(prompts)
        }))
    }

    async fn list_resources(
        &self,
        request: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Result<ListResourcesResult, ErrorData> {
        let registered = self.routers.resources.load_full();
        let after = request.and_then(|params| params.cursor);
        let limit = self.page.saturating_add(1);
        let listing = registered
            .iter()
            .flat_map(|resources| &resources.lists)
            .map(|list| list(self.app.clone(), after.clone(), limit));
        let listed = future::join_all(listing)
            .await
            .into_iter()
            .collect::<Validated<Vec<_>, _>>();
        let listed = listed.ok().map_err(|errors| {
            serde_json::to_value(&errors).map_or_else(fail, |data| ErrorData {
                data: Some(data),
                ..errors.first().clone()
            })
        })?;
        let declared = registered
            .as_deref()
            .into_iter()
            .flat_map(|resources| resources.declared.values().map(|(resource, _)| resource));
        let rows = declared
            .chain(listed.iter().flatten())
            .unique_by(|resource| resource.uri.as_str());
        let (resources, next_cursor) =
            self.paginate(rows, after.as_deref(), |resource| &resource.uri);
        Ok(ListResourcesResult {
            next_cursor,
            ttl_ms: self.ttl_ms,
            cache_scope: self.cache_scope,
            ..ListResourcesResult::with_all_items(resources)
        })
    }

    fn list_resource_templates(
        &self,
        request: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> impl Future<Output = Result<ListResourceTemplatesResult, ErrorData>> + Send {
        let registered = self.routers.resources.load();
        let templates = registered
            .as_deref()
            .into_iter()
            .flat_map(|resources| resources.templates.values().map(|(template, _)| template));
        let (templates, next_cursor) = self.paginate(
            templates,
            request.and_then(|params| params.cursor).as_deref(),
            |template| &template.uri_template,
        );
        ready(Ok(ListResourceTemplatesResult {
            next_cursor,
            ttl_ms: self.ttl_ms,
            cache_scope: self.cache_scope,
            ..ListResourceTemplatesResult::with_all_items(templates)
        }))
    }

    async fn read_resource(
        &self,
        request: ReadResourceRequestParams,
        _: RequestContext<RoleServer>,
    ) -> Result<ReadResourceResponse, ErrorData> {
        let resources = self
            .routers
            .resources
            .load_full()
            .ok_or_else(ErrorData::method_not_found::<ReadResourceRequestMethod>)?;
        let contents = resources
            .resolve(self.app.clone(), &request.uri, |route| &route.read)?
            .await?;
        let cached = self.ttl_ms.into_iter().fold(
            ReadResourceResult::new(contents),
            ReadResourceResult::with_ttl_ms,
        );
        Ok(self
            .cache_scope
            .into_iter()
            .fold(cached, ReadResourceResult::with_cache_scope)
            .into())
    }

    fn get_task(
        &self,
        request: GetTaskParams,
        _: RequestContext<RoleServer>,
    ) -> impl Future<Output = Result<GetTaskResult, ErrorData>> + Send {
        ready(
            self.tasks
                .get_task(&request.task_id)
                .map(GetTaskResult::new),
        )
    }

    fn update_task(
        &self,
        request: UpdateTaskParams,
        _: RequestContext<RoleServer>,
    ) -> impl Future<Output = Result<(), ErrorData>> + Send {
        ready(
            self.tasks
                .update_task(&request.task_id, request.input_responses),
        )
    }

    fn cancel_task(
        &self,
        request: CancelTaskParams,
        _: RequestContext<RoleServer>,
    ) -> impl Future<Output = Result<(), ErrorData>> + Send {
        ready(self.tasks.cancel_task(&request.task_id))
    }
}

impl<A> HubService for Router<A>
where
    A: Server,
{
    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError> {
        let resources =
            self.routers
                .resources
                .load_full()
                .ok_or_else(|| McpError::ResourceNotFound {
                    uri: uri.to_owned(),
                })?;
        let subscribing = resources.resolve(self.app.clone(), uri, |route| &route.subscribe)?;
        let routers = self.routers.clone();
        let uri = uri.to_owned();
        Ok(subscribing
            .map(move |()| routers.notify_resource_updated(uri.clone()))
            .collect())
    }

    async fn drain(&self) {
        self.tasks.shutdown();
        drop(self.paused.with_mut(mem::take));
        self.app.drain().await;
        self.routers.tracker.close();
        self.routers.tracker.wait().await;
    }
}

impl<A> Hub<Router<A>>
where
    A: Server,
{
    pub async fn routed(
        identity: Implementation,
        settings: Settings,
        build: impl AsyncFnOnce(Routers<A>) -> Result<A, A::Error>,
    ) -> Result<Arc<Self>, A::Error> {
        Self::new(async |notifier| Router::new(identity, settings, notifier, build).await).await
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn box_completer<A, Q>(
    complete: impl Fn(A, ArgumentInfo, Option<CompletionContext>) -> Q + Send + Sync + 'static,
) -> Box<
    dyn Fn(
            A,
            ArgumentInfo,
            Option<CompletionContext>,
        ) -> BoxFuture<'static, Result<Vec<String>, ErrorData>>
        + Send
        + Sync,
>
where
    Q: TryFuture<Ok = Vec<String>, Error: Into<ErrorData>> + Send + 'static,
{
    Box::new(move |app, argument, context| {
        complete(app, argument, context).map_err(Into::into).boxed()
    })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) mod resources;
pub(crate) mod tools;
