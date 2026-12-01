use std::sync::Arc;

use rmcp::model::{
    ClientCapabilities, ClientConfig, ClientResult, ConstString as _, CreateMessageRequestMethod, ElicitationCreateRequestMethod, ListRootsRequestMethod, ListRootsResult, PingRequestMethod, Root,
    ServerNotification, ServerRequest,
};
use rmcp::service::{NotificationContext, RequestContext};
use rmcp::{ErrorData, RoleClient, Service};
use tokio::sync::broadcast;
use url::Url;

use super::Forward;
use crate::error::internal;
use crate::shared::Shared;
use crate::{McpError, Unrouted};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Upstream(pub(super) Arc<Shared<Forward>>);

impl Upstream {
    async fn ask(&self, request: ServerRequest) -> Result<ClientResult, ErrorData> {
        let routed = match self.0.service().state.borrow().calls.as_slice() {
            [caller] if caller.initialized => Ok(caller.peer.clone()),
            [_] => Err(Unrouted::InputRequired),
            [] => Err(Unrouted::Idle),
            [_, _, ..] => Err(Unrouted::CallerAmbiguous),
        };
        let method = match &request {
            ServerRequest::CreateMessageRequest(_) => CreateMessageRequestMethod::VALUE,
            ServerRequest::ElicitRequest(_) => ElicitationCreateRequestMethod::VALUE,
            ServerRequest::PingRequest(_) => PingRequestMethod::VALUE,
            ServerRequest::ListRootsRequest(_) => ListRootsRequestMethod::VALUE,
            ServerRequest::CustomRequest(asked) => asked.method.as_str(),
            _ => "request",
        };
        let peer = routed.map_err(|reason| McpError::Unrouted { method: method.to_owned(), reason })?;
        peer.send_request(request).await.map_err(internal)
    }
}

#[expect(deprecated, reason = "rmcp deprecates roots and sampling under SEP-2577, and servers opened with initialize still ask for both")]
impl Service<RoleClient> for Upstream {
    async fn handle_request(&self, request: ServerRequest, _: RequestContext<RoleClient>) -> Result<ClientResult, ErrorData> {
        let forward = self.0.service();
        forward.hear();
        match request {
            ServerRequest::PingRequest(_) => Ok(ClientResult::empty(())),
            ServerRequest::ListRootsRequest(_) => Url::from_directory_path(&forward.policy.root)
                .map(|root| ListRootsResult::new(vec![Root::new(root)]).into())
                .map_err(|()| ErrorData::internal_error(format!("{} is no absolute directory", forward.policy.root.display()), None)),
            asked => self.ask(asked).await,
        }
    }

    async fn handle_notification(&self, notification: ServerNotification, _: NotificationContext<RoleClient>) -> Result<(), ErrorData> {
        let forward = self.0.service();
        forward.hear();
        match notification {
            ServerNotification::ProgressNotification(reported) => forward.progress.handle_notification(reported.params).await,
            ServerNotification::LoggingMessageNotification(logged) => tracing::debug!(level = ?logged.params.level, logger = logged.params.logger, data = %logged.params.data, "server log message"),
            notice @ (ServerNotification::ResourceUpdatedNotification(_)
            | ServerNotification::ResourceListChangedNotification(_)
            | ServerNotification::ToolListChangedNotification(_)
            | ServerNotification::PromptListChangedNotification(_)) => {
                let (Ok(_) | Err(broadcast::error::SendError(_))) = forward.notifier.send(notice);
            }
            ServerNotification::CancelledNotification(_)
            | ServerNotification::SubscriptionsAcknowledgedNotification(_)
            | ServerNotification::TaskStatusNotification(_)
            | ServerNotification::CustomNotification(_)
            | _ => {}
        }
        Ok(())
    }

    fn get_info(&self) -> ClientConfig {
        let capabilities = ClientCapabilities::builder().enable_roots().enable_sampling().enable_elicitation().build();
        ClientConfig::new(capabilities, self.0.service().policy.client.clone())
    }
}
