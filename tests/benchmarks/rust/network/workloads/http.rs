use core::future::{pending, ready};
use core::time::Duration;
use core::{fmt, iter};
use std::io;

use axum::Router;
use axum::routing::post;
use bytes::Bytes;
use criterion::Throughput;
use futures::future::join_all;
use futures::stream;
use http_body_util::{BodyExt as _, Full};
use hyper::client::conn::http2::{self, SendRequest};
use hyper::http::uri::Authority;
use hyper::{Request, Response, StatusCode, Uri, Version};
use hyper_util::rt::{TokioExecutor, TokioIo};
use itertools::iproduct;
use rand::distr::StandardUniform;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_http::{HttpError, bind, serve};
use strum::{IntoStaticStr, VariantArray};
use tokio::net::TcpStream;
use tokio::runtime::{Builder, Runtime};
use tokio_util::task::AbortOnDropHandle;
use validated::Validated;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Streams {
    Multiplexed,
    Fanned,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const REQUESTS: usize = 64;

// --- [MODELS] --------------------------------------------------------------------------

struct Echoes {
    uri: Uri,
    requests: Vec<(SendRequest<Full<Bytes>>, Bytes)>,
    _clients: Vec<AbortOnDropHandle<hyper::Result<()>>>,
    _server: AbortOnDropHandle<Result<(), HttpError>>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum ConnectFault {
    #[error("connection {index} could not open TCP")]
    Open { index: usize, source: io::Error },
    #[error("connection {index} could not negotiate HTTP/2")]
    Handshake { index: usize, source: hyper::Error },
}

#[derive(Debug, thiserror::Error)]
enum ExchangeFault {
    #[error("could not build the echo request")]
    Build(#[from] hyper::http::Error),
    #[error("could not complete the echo exchange")]
    Transport(#[from] hyper::Error),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    iproduct!(Streams::VARIANTS, [1_usize << 10, 1 << 20]).map(|(&streams, bytes)| {
        Case::awaited(
            || Builder::new_multi_thread().enable_all().build(),
            Id::new("serve", streams.into(), Size::Bytes(bytes.strict_cast())),
            Throughput::Bytes((2 * REQUESTS * bytes).strict_cast()),
            move |runtime: &Runtime| {
                runtime.block_on(async {
                    let listeners = must(bind(Authority::from_static("127.0.0.1"), 0).await);
                    let address = listeners.first().0;
                    let server = AbortOnDropHandle::new(tokio::spawn(serve(
                        listeners,
                        |_| Router::new().route("/", post(async |body: Bytes| body)),
                        pending(),
                        ready(()),
                        stream::empty::<()>(),
                        Duration::ZERO,
                    )));
                    let count = match streams {
                        Streams::Multiplexed => 1,
                        Streams::Fanned => REQUESTS,
                    };
                    let connected = join_all((0..count).map(async |index| {
                        let socket = TcpStream::connect(address).await.map_err(|source| ConnectFault::Open { index, source })?;
                        let (sender, connection) = http2::handshake(TokioExecutor::new(), TokioIo::new(socket)).await.map_err(|source| ConnectFault::Handshake { index, source })?;
                        Ok::<_, ConnectFault>((sender, AbortOnDropHandle::new(tokio::spawn(connection))))
                    }))
                    .await;
                    let (senders, clients): (Vec<_>, Vec<_>) =
                        must(connected.into_iter().collect::<Validated<Vec<_>, _>>().ok().map_err(|errors| Refused::joined("connect echo clients", errors))).into_iter().unzip();
                    let payloads = (0..REQUESTS).map(|seed| ChaCha8Rng::seed_from_u64(seed.strict_cast()).sample_iter(StandardUniform).take(bytes).collect::<Bytes>());
                    Echoes { uri: must(format!("http://{address}/").parse()), requests: senders.into_iter().cycle().zip(payloads).collect(), _clients: clients, _server: server }
                })
            },
            async |echoes: &Echoes| {
                join_all(echoes.requests.iter().map(|(sender, payload)| {
                    let (mut sender, uri, payload) = (sender.clone(), echoes.uri.clone(), payload.clone());
                    async move {
                        let request = Request::post(uri).version(Version::HTTP_2).body(Full::new(payload))?;
                        let (head, body) = sender.send_request(request).await?.into_parts();
                        let body = body.collect().await?.to_bytes();
                        Ok::<_, ExchangeFault>(Response::from_parts(head, body))
                    }
                }))
                .await
            },
            |echoes, outcomes| {
                Refused::equal(outcomes.len(), echoes.requests.len(), "one answer per request")?;
                let bodies = iter::zip(&echoes.requests, outcomes)
                    .map(|((_, payload), outcome)| {
                        let response = outcome.as_ref().or_refuse("echo exchange")?;
                        Refused::unless(response.status() == StatusCode::OK, "status 200")?;
                        Refused::unless(response.body() == payload, "echoed bytes")?;
                        Ok(response.body())
                    })
                    .enumerate()
                    .map(|(index, outcome)| outcome.map_err(|fault: Refused| fmt::from_fn(move |formatter| write!(formatter, "request {index}: {fault}"))))
                    .collect::<Validated<Vec<_>, _>>()
                    .ok()
                    .map_err(|errors| Refused::joined("echo responses", errors))?;
                Ok(digest(bodies))
            },
        )
        .pooled()
    })
}
