use core::future::ready;
use core::net::SocketAddr;
use core::pin::{Pin, pin};
use core::time::Duration;
use std::io;

use axum::body::{Body, HttpBody as _};
use axum::extract::Request;
use axum::response::Response;
use axum::{Router, middleware};
use futures::future::Either;
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, TryStreamExt as _, future, stream};
use futures_core::Stream;
use http::uri::Authority;
use http_body_util::{BodyStream, StreamBody};
use itertools::Itertools as _;
use jiff::fmt::friendly::SpanPrinter;
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator as _};
use opentelemetry_semantic_conventions::attribute::{SERVER_ADDRESS, SERVER_PORT};
use rmcp::transport::StreamableHttpService;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use tokio::net::{self, TcpListener};
use tokio::time;
use tokio_util::sync::CancellationToken;

use crate::Connection;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Stage {
    Listen,
    Drain,
    Server,
}

#[derive(Debug, thiserror::Error)]
pub enum ServeError {
    #[error("cannot resolve {authority}")]
    Resolve { authority: Authority, source: io::Error },
    #[error("HTTP {stage} on {address} failed")]
    Endpoint { stage: Stage, address: SocketAddr, source: io::Error },
    #[error("second shutdown request abandoned shutdown with {stage} running")]
    Interrupted { stage: Stage },
    #[error("grace deadline {} abandoned shutdown with {stage} running", SpanPrinter::new().unsigned_duration_to_string(.grace))]
    Expired { stage: Stage, grace: Duration },
}

impl From<ServeError> for sysexits::ExitCode {
    fn from(value: ServeError) -> Self {
        match value {
            ServeError::Resolve { .. } => Self::NoHost,
            ServeError::Endpoint { source, .. } => source.into(),
            ServeError::Interrupted { .. } | ServeError::Expired { .. } => Self::TempFail,
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub async fn bind(authority: Authority, port: u16) -> Result<NEVec<(SocketAddr, TcpListener)>, ServeError> {
    let listen = |address: SocketAddr| {
        TcpListener::bind(address)
            .and_then(|listener| ready(listener.local_addr().map(|bound| (bound, listener))))
            .inspect_ok(|(bound, _)| tracing::info!({ SERVER_ADDRESS } = %bound.ip(), { SERVER_PORT } = bound.port(), "listening"))
            .map_err(move |source| ServeError::Endpoint { stage: Stage::Listen, address, source })
    };
    let host = authority.host();
    let host = host.strip_prefix('[').and_then(|host| host.strip_suffix(']')).unwrap_or(host);
    let (first, rest) = net::lookup_host((host, authority.port_u16().unwrap_or(port)))
        .await
        .and_then(|found| found.unique().try_into_nonempty_iter().ok_or_else(|| io::ErrorKind::AddrNotAvailable.into()))
        .map_err(|source| ServeError::Resolve { authority: authority.clone(), source })?
        .next();
    let head = listen(first).await?;
    let shared = head.0.port();
    stream::iter(rest)
        .then(|mut address| {
            address.set_port(shared);
            listen(address)
        })
        .try_collect::<Vec<_>>()
        .await
        .map(|tail| NEVec::from((head, tail)))
}

pub async fn handle(service: &StreamableHttpService<Connection, LocalSessionManager>, request: Request) -> Response { service.handle(request).await.map(Body::new) }

pub async fn serve(
    listeners: NEVec<(SocketAddr, TcpListener)>,
    router: impl FnOnce(CancellationToken) -> Router,
    ended: impl Future<Output = ()>,
    drain: impl Future<Output = ()>,
    requests: impl Stream,
    grace: Duration,
) -> Result<(), ServeError> {
    let accepting = CancellationToken::new();
    let _accepting_guard = accepting.drop_guard_ref();
    let closing = CancellationToken::new();
    let mut close = Some(closing.drop_guard_ref());
    let servers = run_listeners(listeners, router(closing.clone()), accepting.clone(), closing.clone());

    let mut requests = pin!(requests.fuse());
    let (requested, finishing) = {
        let trigger = pin!(async {
            tokio::select! {
                Some(_) = requests.next() => true,
                () = ended => false,
            }
        });
        match future::select(servers, trigger).await {
            Either::Left((result, _)) => (false, Either::Left(ready(result))),
            Either::Right((requested, running)) => (requested, Either::Right(running)),
        }
    };

    accepting.cancel();
    tracing::info!(requested, "shutting down");
    let outcome = {
        let drained = drain.inspect(|()| drop(close.take()));
        tokio::select! {
            biased;
            ((), result) = future::join(drained, finishing) => Ok(result),
            (Some(_), _) = requests.skip(usize::from(!requested)).into_future() => Err(None),
            () = time::sleep(grace) => Err(Some(grace)),
        }
    };

    outcome.unwrap_or_else(|deadline| {
        let stage = close.map_or(Stage::Server, |_| Stage::Drain);
        Err(deadline.map_or(ServeError::Interrupted { stage }, |elapsed| ServeError::Expired { stage, grace: elapsed }))
    })
}

fn run_listeners(
    listeners: NEVec<(SocketAddr, TcpListener)>,
    router: Router,
    accepting: CancellationToken,
    closing: CancellationToken,
) -> Pin<Box<dyn Future<Output = Result<(), ServeError>> + Send>> {
    let router = router.layer(middleware::map_response(move |response: Response| {
        ready(response.map(|body| match body.size_hint().exact() {
            Some(_) => body,
            None => Body::new(StreamBody::new(BodyStream::new(body).take_until(closing.clone().cancelled_owned()))),
        }))
    }));
    Box::pin(
        listeners
            .into_iter()
            .map(move |(address, listener)| {
                axum::serve(listener, router.clone()).with_graceful_shutdown(accepting.clone().cancelled_owned()).into_future().map_err(move |source| ServeError::Endpoint {
                    stage: Stage::Server,
                    address,
                    source,
                })
            })
            .collect::<stream::FuturesUnordered<_>>()
            .try_collect::<()>(),
    )
}
