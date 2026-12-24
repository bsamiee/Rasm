use core::fmt;
use core::pin::Pin;
use core::task::{Context, Poll};
use std::io;

use rmcp::model::{ClientResult, ServerNotification, ServerRequest};
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, DynService, NotificationContext, RequestContext, RunningService, serve_client_with_lifecycle_and_ct};
use rmcp::transport::async_rw::AsyncRwTransport;
use rmcp::{ErrorData, RoleClient, Service};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio_util::sync::CancellationToken;

// --- [TYPES] ---------------------------------------------------------------------------

pub struct Client(Box<dyn DynService<RoleClient>>);

impl fmt::Debug for Client {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.debug_struct("Client").finish_non_exhaustive() }
}

impl Service<RoleClient> for Client {
    reuse Service::{get_info, supported_protocol_versions} { &self.0 }

    async fn handle_request(&self, request: ServerRequest, context: RequestContext<RoleClient>) -> Result<ClientResult, ErrorData> { DynService::handle_request(&*self.0, request, context).await }

    async fn handle_notification(&self, notification: ServerNotification, context: NotificationContext<RoleClient>) -> Result<(), ErrorData> {
        DynService::handle_notification(&*self.0, notification, context).await
    }
}

struct Reader(Box<dyn AsyncRead + Send + Unpin>);

impl AsyncRead for Reader {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> { Pin::new(&mut *self.0).poll_read(cx, buf) }
}

struct Writer(Box<dyn AsyncWrite + Send + Unpin>);

impl AsyncWrite for Writer {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> { Pin::new(&mut *self.0).poll_write(cx, buf) }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> { Pin::new(&mut *self.0).poll_flush(cx) }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> { Pin::new(&mut *self.0).poll_shutdown(cx) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub async fn connect(
    service: Box<dyn DynService<RoleClient>>,
    reader: Box<dyn AsyncRead + Send + Unpin>,
    writer: Box<dyn AsyncWrite + Send + Unpin>,
    lifecycle: ClientLifecycleMode,
    cancellation: CancellationToken,
) -> Result<RunningService<RoleClient, Client>, Box<ClientInitializeError>> {
    serve_client_with_lifecycle_and_ct(Client(service), AsyncRwTransport::new(Reader(reader), Writer(writer)), lifecycle, cancellation).await.map_err(Box::new)
}
