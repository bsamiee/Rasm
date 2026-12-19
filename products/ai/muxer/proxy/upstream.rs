use std::sync::Arc;

use rasm_mcp::Hub;
use rasm_mcp::errors::{fail, refuse};
use rmcp::handler::client::progress::ProgressDispatcher;
use rmcp::model::{ClientCapabilities, ClientConfig, ClientResult, ServerNotification, ServerRequest};
#[expect(deprecated, reason = "rmcp deprecates roots under SEP-2577, and servers opened with initialize still ask for them")]
use rmcp::model::{ListRootsResult, Root};
use rmcp::service::{NotificationContext, RequestContext};
use rmcp::{ErrorData, RoleClient, Service, ServiceError};
use tokio::sync::{broadcast, oneshot};
use tokio_util::sync::CancellationToken;
use url::Url;

use super::relay::{Callback, Relay};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Upstream {
    pub(super) hub: Arc<Hub<Relay>>,
    pub(super) stopping: CancellationToken,
    pub(super) progress: ProgressDispatcher,
}

#[expect(deprecated, reason = "rmcp deprecates roots and sampling under SEP-2577, and servers opened with initialize still ask for both")]
impl Service<RoleClient> for Upstream {
    async fn handle_request(&self, request: ServerRequest, context: RequestContext<RoleClient>) -> Result<ClientResult, ErrorData> {
        let dispatched = async {
            let relay = self.hub.service();
            relay.hear();
            match request {
                ServerRequest::PingRequest(_) => Ok(ClientResult::empty(())),
                ServerRequest::ListRootsRequest(_) => Ok(ListRootsResult::new(Url::from_directory_path(&relay.command.directory).into_iter().map(Root::new).collect()).into()),
                asked @ (ServerRequest::CreateMessageRequest(_) | ServerRequest::ElicitRequest(_) | ServerRequest::CustomRequest(_)) => {
                    let caller = relay.caller(asked.method())?;
                    let (response, received) = oneshot::channel();
                    caller.send(Callback { request: asked, response }).await.map_err(fail)?;
                    received.await.map_err(fail)?
                }
                _ => Err(refuse(ServiceError::UnexpectedResponse)),
            }
        };
        tokio::select! {
            biased;
            () = self.stopping.cancelled() => Err(refuse(ServiceError::TransportClosed)),
            () = context.ct.cancelled() => Err(refuse(ServiceError::Cancelled { reason: None })),
            result = dispatched => result,
        }
    }

    async fn handle_notification(&self, notification: ServerNotification, _: NotificationContext<RoleClient>) -> Result<(), ErrorData> {
        self.stopping
            .run_until_cancelled(async {
                let relay = self.hub.service();
                relay.hear();
                match notification {
                    ServerNotification::ProgressNotification(reported) => self.progress.handle_notification(reported.params).await,
                    ServerNotification::LoggingMessageNotification(logged) => {
                        tracing::debug!(level = ?logged.params.level, logger = logged.params.logger, data = %logged.params.data, "server log message")
                    }
                    notice @ (ServerNotification::ResourceUpdatedNotification(_)
                    | ServerNotification::ResourceListChangedNotification(_)
                    | ServerNotification::ToolListChangedNotification(_)
                    | ServerNotification::PromptListChangedNotification(_)) => {
                        let (Ok(_) | Err(broadcast::error::SendError(_))) = relay.notifier.send(notice);
                    }
                    _ => {}
                }
            })
            .await;
        Ok(())
    }

    fn get_info(&self) -> ClientConfig {
        let capabilities = ClientCapabilities::builder().enable_roots().enable_sampling().enable_elicitation().build();
        ClientConfig::new(capabilities, rasm_mcp::implementation!())
    }
}
