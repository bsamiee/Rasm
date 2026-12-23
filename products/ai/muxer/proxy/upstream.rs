use std::path::Path;
use std::sync::{Arc, Weak};

use rasm_mcp::errors::{ToolError, fail, refuse};
use rmcp::model::{ClientCapabilities, ClientConfig, ClientResult, ServerNotification, ServerRequest};
use rmcp::service::{NotificationContext, RequestContext};
use rmcp::{ErrorData, RoleClient, Service, ServiceError};
use tokio::sync::{broadcast, oneshot};
use url::Url;

use super::errors::{ProxyError, RouteRefusal};
use super::generation::Generation;
use super::relay::Callback;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Upstream {
    pub(super) directory: Arc<Path>,
    pub(super) notifier: broadcast::Sender<ServerNotification>,
    pub(super) generation: Weak<Generation>,
}

#[expect(deprecated, reason = "rmcp deprecates roots and sampling under SEP-2577, and servers opened with initialize still ask for both")]
impl Service<RoleClient> for Upstream {
    fn get_info(&self) -> ClientConfig { ClientConfig::new(ClientCapabilities::builder().enable_roots().enable_sampling().enable_elicitation().build(), rasm_mcp::implementation!()) }

    async fn handle_request(&self, request: ServerRequest, context: RequestContext<RoleClient>) -> Result<ClientResult, ErrorData> {
        let generation = self.generation.upgrade().ok_or_else(|| refuse(ServiceError::TransportClosed))?;
        generation.hear();
        let dispatched = async {
            match request {
                ServerRequest::PingRequest(_) => Ok(ClientResult::empty(())),
                ServerRequest::ListRootsRequest(_) => Ok(rmcp::model::ListRootsResult::new(Url::from_directory_path(&self.directory).into_iter().map(rmcp::model::Root::new).collect()).into()),
                asked @ (ServerRequest::CreateMessageRequest(_) | ServerRequest::ElicitRequest(_) | ServerRequest::CustomRequest(_)) => {
                    let routed = match &generation.activity.borrow().callers {
                        deref!([caller]) => caller.callbacks.clone().ok_or(RouteRefusal::InputRequired),
                        deref!([]) => Err(RouteRefusal::Idle),
                        deref!([_, _, ..]) => Err(RouteRefusal::CallerAmbiguous),
                    };
                    let caller = routed.map_err(|reason| ErrorData::from(ToolError(ProxyError::Unrouted { method: asked.method().to_owned(), reason })))?;
                    let permit = caller.reserve().await.map_err(fail)?;
                    let (response, received) = oneshot::channel();
                    permit.send(Callback { request: asked, response });
                    received.await.map_err(fail)?
                }
                _ => Err(refuse(ServiceError::UnexpectedResponse)),
            }
        };
        tokio::select! {
            biased;
            () = generation.stopping.cancelled() => Err(refuse(ServiceError::TransportClosed)),
            () = context.ct.cancelled() => Err(refuse(ServiceError::Cancelled { reason: None })),
            result = dispatched => result,
        }
    }

    async fn handle_notification(&self, notification: ServerNotification, _: NotificationContext<RoleClient>) -> Result<(), ErrorData> {
        let generation = self.generation.upgrade().ok_or_else(|| refuse(ServiceError::TransportClosed))?;
        generation.hear();
        match notification {
            ServerNotification::ProgressNotification(reported) => generation.progress.handle_notification(reported.params).await,
            ServerNotification::LoggingMessageNotification(logged) => {
                tracing::debug!(level = ?logged.params.level, logger = logged.params.logger, data = %logged.params.data, "server log message");
            }
            notice @ (ServerNotification::ResourceUpdatedNotification(_)
            | ServerNotification::ResourceListChangedNotification(_)
            | ServerNotification::ToolListChangedNotification(_)
            | ServerNotification::PromptListChangedNotification(_))
                if generation.activity.borrow().linger.is_some() =>
            {
                let _sent = self.notifier.send(notice);
            }
            _ => {}
        }
        Ok(())
    }
}
