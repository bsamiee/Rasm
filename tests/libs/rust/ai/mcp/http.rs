use core::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;

use rasm_mcp::{Hub, HubService};
use rmcp::ServerHandler;
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use tokio::net::TcpListener;
use tokio_util::sync::CancellationToken;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) async fn endpoint<S, T>(hub: &Arc<Hub<S>>, config: StreamableHttpServerConfig, exercise: impl AsyncFnOnce(SocketAddr) -> Result<T, Failure>) -> Result<T, Failure>
where S: HubService + ServerHandler {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let address = listener.local_addr()?;
    let service = hub.http(address, LocalSessionManager::default().into(), config);
    let shutdown = CancellationToken::new();
    let server = axum::serve(listener, axum::Router::new().nest_service("/mcp", service)).with_graceful_shutdown(shutdown.clone().cancelled_owned());
    let workload = async {
        let _shutdown = shutdown.drop_guard();
        exercise(address).await
    };
    let (shutdown_result, outcome) = tokio::join!(server.into_future(), workload);
    shutdown_result?;
    outcome
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod bind;
mod serve;
