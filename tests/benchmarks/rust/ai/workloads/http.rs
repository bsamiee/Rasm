use core::future::{pending, ready};
use core::net::{Ipv4Addr, SocketAddr};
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

// --- [VALUES] --------------------------------------------------------------------------

const REQUESTS: usize = 64;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Streams {
    Multiplexed,
    Fanned,
}

// --- [FIXTURES] ------------------------------------------------------------------------

struct Echoes {
    uri: Uri,
    calls: Vec<(SendRequest<Full<Bytes>>, Bytes)>,
    _clients: Vec<AbortOnDropHandle<hyper::Result<()>>>,
    _server: AbortOnDropHandle<Result<(), ServeError>>,
}

impl Echoes {
    async fn new(streams: Streams, bytes: usize) -> Result<Self, Refused> {
        let front = Ipv4Addr::LOCALHOST.to_string().parse().or_refuse("echo server loopback authority")?;
        let listeners = bind(front, 0).await.or_refuse("echo server binds its loopback listener")?;
        let address = listeners.first().0;
        let router = Router::new().route("/", post(async |body: Bytes| body));
        let server = AbortOnDropHandle::new(tokio::spawn(serve(listeners, |_| router, pending(), ready(()), stream::empty::<()>(), Duration::ZERO)));
        let count = match streams {
            Streams::Multiplexed => 1,
            Streams::Fanned => REQUESTS,
        };
        let connected = join_all((0..count).map(async |index| connect(address).await.map_err(|source| fmt::from_fn(move |formatter| write!(formatter, "connection {index}: {source}"))))).await;
        let (senders, clients) = connected.into_iter().collect::<Validated<(Vec<_>, Vec<_>), _>>().ok().map_err(Refused::joining("connect echo clients"))?;
        let payloads = (0..REQUESTS).map(|seed| ChaCha8Rng::seed_from_u64(seed.strict_cast()).sample_iter(StandardUniform).take(bytes).collect::<Bytes>());
        let uri = format!("http://{address}/").parse().or_refuse("echo server address forms a URI")?;
        Ok(Self { uri, calls: senders.iter().cycle().cloned().zip(payloads).collect(), _clients: clients, _server: server })
    }
}

async fn connect(address: SocketAddr) -> Result<(SendRequest<Full<Bytes>>, AbortOnDropHandle<hyper::Result<()>>), Refused> {
    let socket = TcpStream::connect(address).await.or_refuse("open TCP")?;
    let (sender, connection) = http2::handshake(TokioExecutor::new(), TokioIo::new(socket)).await.or_refuse("negotiate HTTP/2")?;
    Ok((sender, AbortOnDropHandle::new(tokio::spawn(connection))))
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::awaited_per_call(
        || Builder::new_multi_thread().enable_all().build(),
        iproduct!(Streams::VARIANTS, [1_usize << 10, 1 << 20]),
        |(&streams, bytes)| (Id::new("serve", streams.into(), Size::Bytes(bytes.strict_cast())), Throughput::Bytes((2 * REQUESTS * bytes).strict_cast())),
        async |(&streams, bytes)| Echoes::new(streams, bytes).await,
        |echoes| echoes.calls.iter().map(|(sender, payload)| (sender.clone(), Request::post(echoes.uri.clone()).version(Version::HTTP_2).body(Full::new(payload.clone())))).collect::<Vec<_>>(),
        async |_: &Echoes, calls| {
            join_all(calls.into_iter().map(async |(mut sender, request)| {
                let response = sender.send_request(request.or_refuse("build echo request")?).await.or_refuse("send echo request")?;
                Ok::<_, Refused>((response.status(), response.into_body().collect().await.or_refuse("read echo response body")?.to_bytes()))
            }))
            .await
        },
        |echoes, outcomes| {
            Refused::equal(outcomes.len(), echoes.calls.len(), "one answer per request")?;
            let bodies = iter::zip(&echoes.calls, outcomes).enumerate().map(|(index, ((_, payload), outcome))| {
                let body = outcome.as_ref().or_refuse("echo exchange").and_then(|(status, body)| {
                    Refused::equal(*status, StatusCode::OK, "echo status")?;
                    Refused::unless(body == payload, "echoed bytes")?;
                    Ok(body)
                });
                body.map_err(|source: Refused| Refused::from(format!("request {index}: {source}")))
            });
            bodies.collect::<Validated<Vec<_>, _>>().ok().map(digest).map_err(Refused::joining("echo responses"))
        },
    )
    .map(Case::pooled)
}
