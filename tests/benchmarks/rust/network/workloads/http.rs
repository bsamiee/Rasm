use core::error::Error;
use core::future::{pending, ready};
use core::iter;
use core::net::SocketAddr;
use core::time::Duration;

use axum::Router;
use axum::routing::post;
use bytes::Bytes;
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
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_http::{bind, serve};
use strum::{IntoStaticStr, VariantArray};
use tokio::net::TcpStream;
use tokio::runtime::{Builder, Runtime};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Streams {
    Multiplexed,
    Fanned,
}

impl Streams {
    const fn connections(self) -> usize {
        match self {
            Self::Multiplexed => 1,
            Self::Fanned => REQUESTS,
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAYLOADS: [usize; 2] = [1 << 10, 1 << 20];
const REQUESTS: usize = 64;

// --- [MODELS] --------------------------------------------------------------------------

struct Echoes {
    uri: Uri,
    requests: Vec<(SendRequest<Full<Bytes>>, Bytes)>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn connect(address: SocketAddr) -> Result<SendRequest<Full<Bytes>>, Box<dyn Error>> {
    let (sender, connection) = http2::handshake(TokioExecutor::new(), TokioIo::new(TcpStream::connect(address).await?)).await?;
    drop(tokio::spawn(connection));
    Ok(sender)
}

async fn served(streams: Streams, bytes: usize) -> Result<Echoes, Box<dyn Error>> {
    let listeners = bind(Authority::from_static("127.0.0.1"), 0).await?;
    let address = listeners.first().0;
    drop(tokio::spawn(serve(listeners, |_| Router::new().route("/", post(async |body: Bytes| body)), pending(), ready(()), stream::empty::<()>(), Duration::ZERO)));
    let senders = join_all(iter::repeat_n(address, streams.connections()).map(connect)).await.into_iter().try_collect::<Vec<_>>()?;
    let payloads = (0..REQUESTS).map(|seed| ChaCha8Rng::seed_from_u64(seed.strict_cast()).sample_iter(StandardUniform).take(bytes).collect::<Bytes>());
    Ok(Echoes { uri: format!("http://{address}/").parse::<Uri>()?, requests: senders.into_iter().cycle().zip(payloads).collect() })
}

async fn echo(mut sender: SendRequest<Full<Bytes>>, uri: Uri, payload: Bytes) -> Result<Response<Bytes>, Box<dyn Error>> {
    let (head, body) = sender.send_request(Request::post(uri).version(Version::HTTP_2).body(Full::new(payload))?).await?.into_parts();
    Ok(Response::from_parts(head, body.collect().await?.to_bytes()))
}

async fn exchange(echoes: &Echoes) -> Result<Vec<Response<Bytes>>, Box<dyn Error>> {
    join_all(echoes.requests.iter().map(|(sender, payload)| echo(sender.clone(), echoes.uri.clone(), payload.clone()))).await.into_iter().try_collect()
}

fn echoed(echoes: &Echoes, exchanged: &Result<Vec<Response<Bytes>>, Box<dyn Error>>) -> Result<u64, Refused> {
    let responses = exchanged.as_ref().or_refuse("echo exchange")?;
    Refused::equal(responses.len(), echoes.requests.len(), "one answer per request")?;
    iter::zip(&echoes.requests, responses).try_for_each(|((_, payload), response)| {
        Refused::unless(response.status() == StatusCode::OK, "status 200")?;
        Refused::unless(response.body() == payload, "echoed bytes")
    })?;
    Ok(digest(responses.iter().map(Response::body)))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    iproduct!(Streams::VARIANTS, PAYLOADS).map(|(&streams, bytes)| {
        Case::awaited(
            || Builder::new_multi_thread().enable_all().build(),
            Id::new("serve", streams.into(), Size::Bytes(bytes.strict_cast())),
            Throughput::Bytes((2 * REQUESTS * bytes).strict_cast()),
            move |runtime: &Runtime| must(runtime.block_on(served(streams, bytes))),
            exchange,
            echoed,
        )
        .pooled()
    })
}
