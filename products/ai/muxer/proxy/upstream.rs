use std::sync::Arc;

use rasm_mcp::{Hub, ToolError};
use rmcp::model::{ClientCapabilities, ClientConfig, ClientResult, ConstString as _, ServerNotification, ServerRequest};
#[expect(deprecated, reason = "rmcp deprecates roots under SEP-2577, and servers opened with initialize still ask for them")]
use rmcp::model::{ListRootsResult, Root};
use rmcp::service::{NotificationContext, PeerRequestOptions, RequestContext};
use rmcp::{ErrorData, RoleClient, Service, ServiceError};
use tokio::sync::{broadcast, oneshot};
use url::Url;

use super::relay::refuse;
use super::{ProxyError, Relay, RouteRefusal};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Upstream(pub(super) Arc<Hub<Relay>>);

#[expect(deprecated, reason = "rmcp deprecates roots and sampling under SEP-2577, and servers opened with initialize still ask for both")]
impl Service<RoleClient> for Upstream {
    async fn handle_request(&self, request: ServerRequest, context: RequestContext<RoleClient>) -> Result<ClientResult, ErrorData> {
        let relay = self.0.service();
        relay.hear();
        let method = match &request {
            ServerRequest::PingRequest(_) => return Ok(ClientResult::empty(())),
            ServerRequest::ListRootsRequest(_) => {
                let root = Url::from_directory_path(&relay.policy.root).map_err(|()| ErrorData::from(ToolError(ProxyError::Root { root: relay.policy.root.clone() })))?;
                return Ok(ListRootsResult::new(vec![Root::new(root)]).into());
            }
            ServerRequest::CreateMessageRequest(asked) => asked.method.as_str(),
            ServerRequest::ElicitRequest(asked) => asked.method.as_str(),
            ServerRequest::CustomRequest(asked) => asked.method.as_str(),
            _ => "request",
        };
        let routed = match &relay.state.borrow().calls {
            [caller] if caller.initialized => Ok(caller.peer.clone()),
            [_] => Err(RouteRefusal::InputRequired),
            [] => Err(RouteRefusal::Idle),
            [_, _, ..] => Err(RouteRefusal::CallerAmbiguous),
        };
        let caller = routed.map_err(|reason| ErrorData::from(ToolError(ProxyError::Unrouted { method: method.to_owned(), reason })))?;
        let mut asked = caller.send_cancellable_request(request, PeerRequestOptions::no_options()).await.map_err(refuse)?;
        let received = tokio::select! {
            received = &mut asked.rx => received,
            () = context.ct.cancelled() => return asked.cancel(None).await.map_err(refuse).and(Err(refuse(ServiceError::Cancelled { reason: None }))),
        };
        match received {
            Ok(answer) => answer.map_err(refuse),
            Err(oneshot::error::RecvError { .. }) => Err(refuse(ServiceError::TransportClosed)),
        }
    }

    async fn handle_notification(&self, notification: ServerNotification, _: NotificationContext<RoleClient>) -> Result<(), ErrorData> {
        let relay = self.0.service();
        relay.hear();
        match notification {
            ServerNotification::ProgressNotification(reported) => relay.progress.handle_notification(reported.params).await,
            ServerNotification::LoggingMessageNotification(logged) => tracing::debug!(level = ?logged.params.level, logger = logged.params.logger, data = %logged.params.data, "server log message"),
            notice @ (ServerNotification::ResourceUpdatedNotification(_)
            | ServerNotification::ResourceListChangedNotification(_)
            | ServerNotification::ToolListChangedNotification(_)
            | ServerNotification::PromptListChangedNotification(_)) => {
                let (Ok(_) | Err(broadcast::error::SendError(_))) = relay.notifier.send(notice);
            }
            _ => {}
        }
        Ok(())
    }

    fn get_info(&self) -> ClientConfig {
        let capabilities = ClientCapabilities::builder().enable_roots().enable_sampling().enable_elicitation().build();
        ClientConfig::new(capabilities, self.0.service().policy.client.clone())
    }
}
