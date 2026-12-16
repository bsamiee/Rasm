use core::future::ready;
use core::net::SocketAddr;
use core::pin::pin;
use core::time::Duration;
use std::io;

use axum::body::{Body, HttpBody as _};
use axum::response::Response;
use axum::{Router, middleware};
use futures::{StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use futures_core::Stream;
use http::uri::Authority;
use jiff::fmt::friendly::SpanPrinter;
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator as _};
use opentelemetry_semantic_conventions::attribute::{SERVER_ADDRESS, SERVER_PORT};
use tokio::net::{self, TcpListener};
use tokio::task::JoinSet;
use tokio::time;
use tokio_util::sync::CancellationToken;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Stage {
    Drain,
    Server,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const TARGET: &str = env!("CARGO_CRATE_NAME");

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum HttpError {
    #[error("cannot resolve {authority}")]
    Resolve { authority: Authority, source: io::Error },
    #[error("cannot listen on {address}")]
    Listen { address: SocketAddr, source: io::Error },
    #[error("second shutdown request abandoned shutdown with {stage} running")]
    Interrupted { stage: Stage },
    #[error("grace deadline {} abandoned shutdown with {stage} running", SpanPrinter::new().unsigned_duration_to_string(.grace))]
    Expired { stage: Stage, grace: Duration },
}

impl From<HttpError> for sysexits::ExitCode {
    fn from(value: HttpError) -> Self {
        match value {
            HttpError::Resolve { .. } => Self::NoHost,
            HttpError::Listen { source, .. } => source.into(),
            HttpError::Interrupted { .. } | HttpError::Expired { .. } => Self::TempFail,
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub async fn bind(authority: Authority, port: u16) -> Result<NEVec<(SocketAddr, TcpListener)>, HttpError> {
    let listen = |address: SocketAddr| {
        TcpListener::bind(address)
            .and_then(|listener| ready(listener.local_addr().map(|bound| (bound, listener))))
            .inspect_ok(|(bound, _)| tracing::info!({ SERVER_ADDRESS } = %bound.ip(), { SERVER_PORT } = bound.port(), "listening"))
            .map_err(move |source| HttpError::Listen { address, source })
    };
    let (first, rest) = net::lookup_host(format!("{}:{}", authority.host(), authority.port_u16().unwrap_or(port)))
        .await
        .and_then(|found| found.try_into_nonempty_iter().ok_or_else(|| io::ErrorKind::AddrNotAvailable.into()))
        .map_err(|source| HttpError::Resolve { authority, source })?
        .next();
    let head = listen(first).await?;
    let shared = head.0.port();
    stream::iter(rest)
        .then(async |mut address| {
            address.set_port(shared);
            listen(address).await
        })
        .try_collect::<Vec<_>>()
        .await
        .map(|tail| NEVec::from((head, tail)))
}

pub async fn serve(
    listeners: NEVec<(SocketAddr, TcpListener)>,
    router: impl FnOnce(CancellationToken) -> Router,
    ended: impl Future<Output = ()>,
    drain: impl Future<Output = ()>,
    requests: impl Stream,
    grace: Duration,
) -> Result<(), HttpError> {
    let closing = CancellationToken::new();
    let _closing_guard = closing.drop_guard_ref();
    let ending = closing.clone();
    let router = router(closing.clone()).layer(middleware::map_response(move |response: Response| {
        ready(response.map(|body| match body.size_hint().exact() {
            Some(_) => body,
            None => Body::from_stream(body.into_data_stream().take_until(ending.clone().cancelled_owned())),
        }))
    }));
    let servers = listeners.into_iter().map(|(_, listener)| axum::serve(listener, router.clone()).with_graceful_shutdown(closing.clone().cancelled_owned()).into_future()).collect::<JoinSet<_>>();
    let mut requests = pin!(requests.fuse());
    let requested = tokio::select! {
        Some(_) = requests.next() => true,
        () = ended => false,
    };
    tracing::info!(requested, "shutting down");
    let closed = async {
        drain.await;
        closing.cancel();
        servers.join_all().await;
    };
    let stage = || {
        if closing.is_cancelled() { Stage::Server } else { Stage::Drain }
    };
    tokio::select! {
        biased;
        () = closed => Ok(()),
        (Some(_), _) = requests.skip(usize::from(!requested)).into_future() => Err(HttpError::Interrupted { stage: stage() }),
        () = time::sleep(grace) => Err(HttpError::Expired { stage: stage(), grace }),
    }
}
