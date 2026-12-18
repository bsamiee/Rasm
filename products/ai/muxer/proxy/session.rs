use core::net::SocketAddr;
use std::borrow::Cow;
use std::sync::{Arc, OnceLock, Weak};

use futures::future::OptionFuture;
use http::request::Parts;
use rasm_mcp::{Connection, McpError, ToolError, fail, refuse};
use rmcp::model::{
    CallToolRequestParams, CallToolResponse, CancelTaskParams, CancelledNotificationParam, CompleteRequestParams, CompleteResult, CustomNotification, CustomRequest, CustomResult,
    GetPromptRequestParams, GetPromptResponse, GetSkillRequestParams, GetSkillResult, GetTaskParams, GetTaskResult, InitializeRequestParams, InitializeResult, ListPromptsResult,
    ListResourceTemplatesResult, ListResourcesResult, ListSkillsResult, ListToolsResult, PaginatedRequestParams, ProgressNotificationParam, ProtocolVersion, ReadResourceDirectoryRequestParams,
    ReadResourceDirectoryResult, ReadResourceRequestParams, ReadResourceResponse, ServerCapabilities, ServerConfig, SubscribeRequestParams, Tool, UnsubscribeRequestParams, UpdateTaskParams,
};
use rmcp::service::{NotificationContext, RequestContext};
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::transport::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{ErrorData, RoleServer, ServerHandler};
use tokio::sync::OnceCell;
use url::Url;

use super::relay::Relay;
use super::{Proxy, ProxyError, RootRefusal};
use crate::Daemon;
use crate::command::{Command, Endpoint};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Session {
    daemon: Weak<Daemon>,
    endpoint: OnceLock<Endpoint> = OnceLock::new(),
    initialized: OnceLock<NotificationContext<RoleServer>> = OnceLock::new(),
    connection: OnceCell<Connection<Relay>> = OnceCell::const_new(),
}

impl Session {
    pub(crate) fn http(daemon: Weak<Daemon>, bound: SocketAddr) -> StreamableHttpService<Self, LocalSessionManager> {
        rasm_mcp::streamable_http(bound, move || Ok(Self { daemon: daemon.clone(), .. }), Arc::default(), StreamableHttpServerConfig::default())
    }

    #[expect(deprecated, reason = "rmcp deprecates roots under SEP-2577, and clients opened with initialize still answer them")]
    async fn bound(&self, context: &RequestContext<RoleServer>) -> Result<&Connection<Relay>, ErrorData> {
        self.connection
            .get_or_try_init(|| async {
                let (daemon, endpoint) = (self.daemon.upgrade().ok_or(McpError::Stopping)?, self.endpoint.get().ok_or(ToolError(ProxyError::Unrooted { reason: RootRefusal::Unaddressed }))?);
                let command = context
                    .peer
                    .list_roots()
                    .await
                    .map_err(refuse)?
                    .roots
                    .into_iter()
                    .filter_map(|root| Url::parse(&root.uri).ok()?.to_file_path().ok())
                    .find_map(|directory| Command::at(endpoint.clone(), directory))
                    .ok_or(ToolError(ProxyError::Unrooted { reason: RootRefusal::Unusable }))?;
                let connection = daemon.proxy(&command).await.value().hub.connection();
                OptionFuture::from(self.initialized.get().cloned().map(|initialized| connection.on_initialized(initialized))).await;
                Ok::<_, ErrorData>(connection)
            })
            .await
    }
}

macro_rules! forward {
    (requests { $($(#[$attribute:meta])* $method:ident($params:ty) -> $answer:ty;)* } notifications { $($notified:ident($($notification:ident: $carried:ty)?);)* }) => {
        $(
            $(#[$attribute])*
            async fn $method(&self, request: $params, context: RequestContext<RoleServer>) -> Result<$answer, ErrorData> { self.bound(&context).await?.$method(request, context).await }
        )*
        $(
            async fn $notified(&self, $($notification: $carried,)? context: NotificationContext<RoleServer>) {
                OptionFuture::from(self.connection.get().map(|bound| bound.$notified($($notification,)? context))).await.unwrap_or_default()
            }
        )*
    };
}

impl ServerHandler for Session {
    forward! {
        requests {
            complete(CompleteRequestParams) -> CompleteResult;
            get_prompt(GetPromptRequestParams) -> GetPromptResponse;
            list_prompts(Option<PaginatedRequestParams>) -> ListPromptsResult;
            list_resources(Option<PaginatedRequestParams>) -> ListResourcesResult;
            list_resource_templates(Option<PaginatedRequestParams>) -> ListResourceTemplatesResult;
            read_resource(ReadResourceRequestParams) -> ReadResourceResponse;
            call_tool(CallToolRequestParams) -> CallToolResponse;
            list_tools(Option<PaginatedRequestParams>) -> ListToolsResult;
            get_task(GetTaskParams) -> GetTaskResult;
            update_task(UpdateTaskParams) -> ();
            cancel_task(CancelTaskParams) -> ();
            list_skills(Option<PaginatedRequestParams>) -> ListSkillsResult;
            get_skill(GetSkillRequestParams) -> GetSkillResult;
            read_resource_directory(ReadResourceDirectoryRequestParams) -> ReadResourceDirectoryResult;
            on_custom_request(CustomRequest) -> CustomResult;
            #[expect(deprecated, reason = "sessions opened with initialize take resources/subscribe, which rmcp deprecates for subscriptions/listen")]
            subscribe(SubscribeRequestParams) -> ();
            #[expect(deprecated, reason = "sessions opened with initialize take resources/unsubscribe, which rmcp deprecates for subscriptions/listen")]
            unsubscribe(UnsubscribeRequestParams) -> ();
        }
        notifications {
            on_cancelled(notification: CancelledNotificationParam);
            on_progress(notification: ProgressNotificationParam);
            on_roots_list_changed();
            on_custom_notification(notification: CustomNotification);
        }
    }

    async fn initialize(&self, request: InitializeRequestParams, context: RequestContext<RoleServer>) -> Result<InitializeResult, ErrorData> {
        request.capabilities.roots.is_some().ok_or(ToolError(ProxyError::Unrooted { reason: RootRefusal::Unoffered }))?;
        let parts = context.extensions.get::<Parts>().ok_or(ToolError(ProxyError::Unrooted { reason: RootRefusal::Unaddressed }))?;
        let (Ok(()) | Err(_)) = self.endpoint.set(Endpoint::read(parts).map_err(fail)?);
        context.peer.set_peer_info(request.clone());
        self.negotiate_initialize(&request)
    }

    async fn on_initialized(&self, context: NotificationContext<RoleServer>) {
        let (Ok(()) | Err(_)) = self.initialized.set(context.clone());
        OptionFuture::from(self.connection.get().map(|bound| bound.on_initialized(context))).await.unwrap_or_default()
    }

    fn get_tool(&self, name: &str) -> Option<Tool> { self.connection.get().and_then(|bound| bound.get_tool(name)) }

    fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> { Cow::Borrowed(ProtocolVersion::known_up_to(&ProtocolVersion::LATEST_WITH_INITIALIZE)) }

    fn get_info(&self) -> ServerConfig {
        let known = |proxy: &Proxy| {
            let relay = proxy.hub.service();
            let linked = relay.state.borrow().uplink.is_some();
            linked.then(|| ServerHandler::get_info(relay))
        };
        let declared = || {
            let capabilities = ServerCapabilities::builder()
                .enable_completions()
                .enable_prompts()
                .enable_prompts_list_changed()
                .enable_resources()
                .enable_resources_list_changed()
                .enable_resources_subscribe()
                .enable_tools()
                .enable_tool_list_changed()
                .build();
            ServerConfig::new(capabilities).with_server_info(rasm_mcp::implementation!())
        };
        match (self.connection.get(), self.daemon.upgrade(), self.endpoint.get()) {
            (Some(bound), _, _) => ServerHandler::get_info(bound),
            (None, Some(daemon), Some(endpoint)) => daemon.proxies.iter().filter(|(command, _)| command.endpoint == *endpoint).find_map(|(_, proxy)| known(&proxy)).unwrap_or_else(declared),
            (None, None, _) | (None, Some(_), None) => declared(),
        }
    }
}
