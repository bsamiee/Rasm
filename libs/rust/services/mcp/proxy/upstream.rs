use std::borrow::Cow;
use std::sync::Arc;

use rmcp::model::{
    ClientCapabilities, ClientCapabilitiesBuilder, ClientConfig, ClientResult, ConstString as _, CreateMessageRequestMethod, ElicitationCapability, ElicitationCreateRequestMethod,
    ListRootsRequestMethod, ListRootsResult, PingRequestMethod, ProtocolVersion, RootsCapabilities, SamplingCapability, ServerNotification, ServerRequest,
};
use rmcp::service::{NotificationContext, RequestContext};
use rmcp::{ErrorData, RoleClient, Service};
use tokio::sync::broadcast;
use url::Url;

use super::{Caller, Inner};
use crate::error::internal;
use crate::{McpError, Unrouted};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(super) struct Upstream {
    inner: Arc<Inner>,
    notifier: broadcast::Sender<ServerNotification>,
}

impl Upstream {
    pub(super) const fn new(inner: Arc<Inner>, notifier: broadcast::Sender<ServerNotification>) -> Self { Self { inner, notifier } }

    #[expect(deprecated, reason = "rmcp deprecates its roots types under SEP-2577, and servers opened with initialize still list roots")]
    fn roots(&self) -> Result<ClientResult, ErrorData> {
        let root = Url::from_directory_path(&self.inner.policy.root).map_err(|()| ErrorData::internal_error(format!("{} is no absolute directory", self.inner.policy.root.display()), None))?;
        Ok(ListRootsResult::new(vec![rmcp::model::Root::new(root.to_string())]).into())
    }

    async fn ask(&self, request: ServerRequest) -> Result<ClientResult, ErrorData> {
        let method = match &request {
            ServerRequest::CreateMessageRequest(_) => CreateMessageRequestMethod::VALUE,
            ServerRequest::ElicitRequest(_) => ElicitationCreateRequestMethod::VALUE,
            ServerRequest::PingRequest(_) => PingRequestMethod::VALUE,
            ServerRequest::ListRootsRequest(_) => ListRootsRequestMethod::VALUE,
            ServerRequest::CustomRequest(asked) => asked.method.as_str(),
            _ => "request",
        }
        .to_owned();
        match self.inner.callers().as_slice() {
            [Caller { peer, initialized: true, key: _ }] => peer.send_request(request).await.map_err(internal),
            [Caller { peer: _, initialized: false, key: _ }] => Err(McpError::Unrouted { method, reason: Unrouted::InputRequired }.into()),
            [] => Err(McpError::Unrouted { method, reason: Unrouted::Idle }.into()),
            [_, _, ..] => Err(McpError::Unrouted { method, reason: Unrouted::CallerAmbiguous }.into()),
        }
    }
}

impl Service<RoleClient> for Upstream {
    async fn handle_request(&self, request: ServerRequest, _: RequestContext<RoleClient>) -> Result<ClientResult, ErrorData> {
        self.inner.hear();
        match request {
            ServerRequest::PingRequest(_) => Ok(ClientResult::empty(())),
            ServerRequest::ListRootsRequest(_) => self.roots(),
            asked => self.ask(asked).await,
        }
    }

    async fn handle_notification(&self, notification: ServerNotification, _: NotificationContext<RoleClient>) -> Result<(), ErrorData> {
        self.inner.hear();
        match notification {
            ServerNotification::ProgressNotification(reported) => self.inner.progress.handle_notification(reported.params).await,
            ServerNotification::LoggingMessageNotification(logged) => tracing::debug!(level = ?logged.params.level, logger = logged.params.logger, data = %logged.params.data, "server log message"),
            notice @ (ServerNotification::ResourceUpdatedNotification(_)
            | ServerNotification::ResourceListChangedNotification(_)
            | ServerNotification::ToolListChangedNotification(_)
            | ServerNotification::PromptListChangedNotification(_)) =>
                if let Err(broadcast::error::SendError(unheard)) = self.notifier.send(notice) {
                    tracing::trace!(?unheard, "server notification had no listener");
                },
            ServerNotification::CancelledNotification(_)
            | ServerNotification::SubscriptionsAcknowledgedNotification(_)
            | ServerNotification::TaskStatusNotification(_)
            | ServerNotification::CustomNotification(_)
            | _ => {}
        }
        Ok(())
    }

    fn get_info(&self) -> ClientConfig {
        let declared = ClientCapabilitiesBuilder {
            roots: Some(RootsCapabilities::default()),
            sampling: Some(SamplingCapability::default()),
            elicitation: Some(ElicitationCapability::default()),
            ..ClientCapabilities::builder()
        };
        ClientConfig::new(declared.build(), self.inner.policy.client.clone()).with_protocol_version(ProtocolVersion::LATEST_WITH_INITIALIZE)
    }

    fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> { Cow::Borrowed(ProtocolVersion::KNOWN_VERSIONS) }
}
