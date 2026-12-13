use std::sync::Arc;

use rasm_mcp::{Hub, ToolError, refuse};
use rmcp::model::{ClientCapabilities, ClientConfig, ClientResult, ConstString as _, ServerNotification, ServerRequest};
#[expect(deprecated, reason = "rmcp deprecates roots under SEP-2577, and servers opened with initialize still ask for them")]
use rmcp::model::{ListRootsResult, Root};
use rmcp::service::{NotificationContext, PeerRequestOptions, RequestContext};
use rmcp::{ErrorData, Peer, RoleClient, RoleServer, Service, ServiceError};
use tokio::sync::{broadcast, oneshot};
use url::Url;

use super::{ProxyError, Relay, RouteRefusal};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Upstream(pub(super) Arc<Hub<Relay>>);

#[expect(deprecated, reason = "rmcp deprecates roots and sampling under SEP-2577, and servers opened with initialize still ask for both")]
impl Service<RoleClient> for Upstream {
    async fn handle_request(&self, request: ServerRequest, context: RequestContext<RoleClient>) -> Result<ClientResult, ErrorData> {
        let relay = self.0.service();
        relay.hear();
        let route = |method: &str| {
            match &relay.state.borrow().calls {
                [caller] if caller.initialized => Ok(caller.peer.clone()),
                [_] => Err(RouteRefusal::InputRequired),
                [] => Err(RouteRefusal::Idle),
                [_, _, ..] => Err(RouteRefusal::CallerAmbiguous),
            }
            .map_err(|reason| ErrorData::from(ToolError(ProxyError::Unrouted { method: method.to_owned(), reason })))
        };
        let routed = async |caller: Result<Peer<RoleServer>, ErrorData>, request: ServerRequest| {
            let mut asked = caller?.send_cancellable_request(request, PeerRequestOptions::no_options()).await.map_err(refuse)?;
            tokio::select! {
                received = &mut asked.rx => received.map_err(|oneshot::error::RecvError { .. }| ServiceError::TransportClosed).flatten(),
                () = context.ct.cancelled() => asked.cancel(None).await.and(Err(ServiceError::Cancelled { reason: None })),
            }
            .map_err(refuse)
        };
        match request {
            ServerRequest::PingRequest(_) => Ok(ClientResult::empty(())),
            ServerRequest::ListRootsRequest(_) => Ok(ListRootsResult::new(Url::from_directory_path(&relay.command.directory).into_iter().map(Root::new).collect()).into()),
            ServerRequest::CreateMessageRequest(asked) => routed(route(asked.method.as_str()), asked.into()).await,
            ServerRequest::ElicitRequest(asked) => routed(route(asked.method.as_str()), asked.into()).await,
            ServerRequest::CustomRequest(asked) => routed(route(&asked.method), asked.into()).await,
            _ => Err(refuse(ServiceError::UnexpectedResponse)),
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
        ClientConfig::new(capabilities, rasm_mcp::implementation!())
    }
}
