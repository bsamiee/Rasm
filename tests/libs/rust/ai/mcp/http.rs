use core::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;

use rasm_mcp::{Hub, Publisher};
use rmcp::ServerHandler;
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use tokio::net::TcpListener;

use crate::errors::Failure;

// --- [MODULES] -------------------------------------------------------------------------

mod bind;
mod serve;

// --- [FIXTURES] ------------------------------------------------------------------------

pub(super) async fn endpoint<S, T>(hub: &Arc<Hub<S>>, config: StreamableHttpServerConfig, exercise: impl AsyncFnOnce(SocketAddr) -> Result<T, Failure>) -> Result<T, Failure>
where S: Publisher + ServerHandler {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let address = listener.local_addr()?;
    let shutdown = config.cancellation_token.child_token();
    let service = hub.http(address, LocalSessionManager::default().into(), config.with_cancellation_token(shutdown.clone()));
    let server = axum::serve(listener, axum::Router::new().nest_service("/mcp", service)).with_graceful_shutdown(shutdown.clone().cancelled_owned());
    let workload = async {
        let _shutdown = shutdown.drop_guard();
        exercise(address).await
    };
    let (shutdown_result, outcome) = tokio::join!(server.into_future(), workload);
    shutdown_result?;
    outcome
}
