use core::future::{pending, ready};
use core::time::Duration;
use core::{fmt, iter};

use axum::Router;
use axum::routing::post;
use bytes::Bytes;
use criterion::Throughput;
use futures::future::join_all;
use futures::stream;
use http_body_util::{BodyExt as _, Full};
use hyper::client::conn::http2::{self, SendRequest};
use hyper::http::uri::Authority;
use hyper::{Request, StatusCode, Uri, Version};
use hyper_util::rt::{TokioExecutor, TokioIo};
use itertools::iproduct;
use rand::distr::StandardUniform;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest};
use rasm_mcp::http::{ServeError, bind, serve};
use strum::{IntoStaticStr, VariantArray};
use tokio::net::TcpStream;
use tokio::runtime::Builder;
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
    _server: AbortOnDropHandle<Result<(), ServeError>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn echoed<'outcome>(index: usize, payload: &Bytes, outcome: &'outcome Result<(StatusCode, Bytes), Refused>) -> Result<&'outcome Bytes, impl fmt::Display> {
    outcome
        .as_ref()
        .or_refuse("echo exchange")
        .and_then(|(status, body)| {
            Refused::equal(*status, StatusCode::OK, "echo status")?;
            Refused::unless(body == payload, "echoed bytes").map(|()| body)
        })
        .map_err(|fault| fmt::from_fn(move |formatter| write!(formatter, "request {index}: {fault}")))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::awaited_per_call(
        || Builder::new_multi_thread().enable_all().build(),
        iproduct!(Streams::VARIANTS, [1_usize << 10, 1 << 20]),
        |(&streams, bytes)| (Id::new("serve", streams.into(), Size::Bytes(bytes.strict_cast())), Throughput::Bytes((2 * REQUESTS * bytes).strict_cast())),
        async |(&streams, bytes)| {
            let listeners = bind(Authority::from_static("127.0.0.1"), 0).await.or_refuse("echo server binds its loopback listener")?;
            let address = listeners.first().0;
            let server =
                AbortOnDropHandle::new(tokio::spawn(serve(listeners, |_| Router::new().route("/", post(async |body: Bytes| body)), pending(), ready(()), stream::empty::<()>(), Duration::ZERO)));
            let count = match streams {
                Streams::Multiplexed => 1,
                Streams::Fanned => REQUESTS,
            };
            let connected = join_all((0..count).map(async |index| {
                let socket = TcpStream::connect(address).await.map_err(|source| Refused::from(format!("connection {index} could not open TCP: {source}")))?;
                let (sender, connection) =
                    http2::handshake(TokioExecutor::new(), TokioIo::new(socket)).await.map_err(|source| Refused::from(format!("connection {index} could not negotiate HTTP/2: {source}")))?;
                Ok::<_, Refused>((sender, AbortOnDropHandle::new(tokio::spawn(connection))))
            }))
            .await;
            let (senders, clients) = connected.into_iter().collect::<Validated<(Vec<_>, Vec<_>), _>>().ok().map_err(Refused::joining("connect echo clients"))?;
            let payloads = (0..REQUESTS).map(|seed| ChaCha8Rng::seed_from_u64(seed.strict_cast()).sample_iter(StandardUniform).take(bytes).collect::<Bytes>());
            let uri = format!("http://{address}/").parse().or_refuse("echo server address forms a URI")?;
            Ok(Echoes { uri, requests: senders.iter().cycle().cloned().zip(payloads).collect(), _clients: clients, _server: server })
        },
        |echoes| echoes.requests.iter().map(|(_, payload)| Request::post(echoes.uri.clone()).version(Version::HTTP_2).body(Full::new(payload.clone()))).collect::<Vec<_>>(),
        async |echoes: &Echoes, requests| {
            join_all(iter::zip(&echoes.requests, requests).map(async |((sender, _), request)| {
                let response = sender.clone().send_request(request.or_refuse("build echo request")?).await.or_refuse("send echo request")?;
                Ok::<_, Refused>((response.status(), response.into_body().collect().await.or_refuse("read echo response body")?.to_bytes()))
            }))
            .await
        },
        |echoes, outcomes| {
            Refused::equal(outcomes.len(), echoes.requests.len(), "one answer per request")?;
            let bodies = iter::zip(&echoes.requests, outcomes)
                .enumerate()
                .map(|(index, ((_, payload), outcome))| echoed(index, payload, outcome))
                .collect::<Validated<Vec<_>, _>>()
                .ok()
                .map_err(Refused::joining("echo responses"))?;
            Ok(digest(bodies))
        },
    )
    .map(Case::pooled)
}
