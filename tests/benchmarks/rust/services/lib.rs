use core::future::ready;
use core::iter::repeat_with;
use core::net::SocketAddr;
use core::time::Duration;
use std::io;

use axum::Router;
use axum::routing::post;
use bytes::Bytes;
use futures::future::join_all;
use futures::stream;
use http::header::HOST;
use http::{Method, Request, StatusCode, Version};
use http_body_util::{BodyExt as _, Full};
use hyper::client::conn::http2::{SendRequest, handshake};
use hyper_util::rt::{TokioExecutor, TokioIo};
use rasm_bench::{BenchError, NativeOptions, NativeReport, SeededRng, assert_digest, digest};
use rasm_http::{HttpError, bind, serve};
use tokio::net::TcpStream;
use tokio::runtime::Builder;
use tokio::task::{JoinSet, yield_now};
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Contention {
    Idle,
    Busy,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const GROUP: &str = "http";
const NATIVE_SAMPLES: usize = 10;
const WORKERS: usize = 4;
const STREAMS: u16 = 2;
const DEADLINE: Duration = Duration::from_secs(60);
const GRACE: Duration = Duration::from_secs(5);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Case {
    payload_kib: u16,
    clients: u16,
    contention: Contention,
}

impl Case {
    #[must_use]
    pub fn id(self) -> String {
        let mode = match self.contention {
            Contention::Idle => "idle",
            Contention::Busy => "busy",
        };
        let payload = if self.payload_kib.is_multiple_of(1024) { format!("{}MiB", self.payload_kib / 1024) } else { format!("{}KiB", self.payload_kib) };
        format!("session/{payload}/{}-clients/{mode}", self.clients)
    }

    #[must_use]
    pub fn name(self) -> String { format!("{GROUP}/{}", self.id()) }

    #[must_use]
    pub fn transfer_bytes(self) -> u64 { 2 * u64::from(self.clients) * u64::from(STREAMS) * u64::from(self.payload_kib) * 1024 }
}

#[derive(Debug)]
pub struct Fixture {
    case: Case,
    payloads: Vec<Vec<Bytes>>,
    expected: u64,
}

impl Fixture {
    #[must_use]
    pub fn new(case: Case) -> Self {
        let payloads = (0..case.clients)
            .map(|client| {
                let mut source = SeededRng::new(u64::from(client));
                repeat_with(|| Bytes::from(source.by_ref().flat_map(u64::to_le_bytes).take(usize::from(case.payload_kib) * 1024).collect::<Vec<_>>())).take(usize::from(STREAMS)).collect::<Vec<_>>()
            })
            .collect::<Vec<_>>();
        let expected = aggregate(payloads.iter().flatten().map(|body| digest(body)));
        Self { case, payloads, expected }
    }

    pub fn run(&self) -> Result<u64, Failure> { Builder::new_multi_thread().worker_threads(WORKERS).enable_all().build()?.block_on(async { timeout(DEADLINE, self.session()).await })? }

    async fn session(&self) -> Result<u64, Failure> {
        let listeners = bind("127.0.0.1".parse()?, 0).await?;
        let address = listeners.first().0;
        let ended = CancellationToken::new();
        let server = serve(listeners, |_| Router::new().route("/echo", post(async |body: Bytes| body)), ended.cancelled(), ready(()), stream::empty::<()>(), GRACE);
        let exchange = async {
            let _ended = ended.drop_guard_ref();
            let busy_workers = match self.case.contention {
                Contention::Idle => 0,
                Contention::Busy => 2 * WORKERS,
            };
            let contention = repeat_with(|| contend(ended.clone())).take(busy_workers).collect::<JoinSet<_>>();
            let clients = self.payloads.iter().cloned().enumerate().map(|(index, bodies)| client(address, index, bodies)).collect::<JoinSet<_>>();
            let receipts = clients.join_all().await;
            ended.cancel();
            contention.join_all().await;
            receipts.into_iter().collect::<Result<Vec<_>, Failure>>()
        };
        let (served, received) = tokio::join!(server, exchange);
        served?;
        let mut received = received?;
        received.sort_unstable_by_key(|(index, _)| *index);
        let actual = aggregate(received.into_iter().flat_map(|(_, digests)| digests));
        assert_digest(self.expected, actual)?;
        Ok(actual)
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum Failure {
    #[error(transparent)]
    Bench(#[from] BenchError),
    #[error(transparent)]
    Server(#[from] HttpError),
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Authority(#[from] http::uri::InvalidUri),
    #[error(transparent)]
    Request(#[from] http::Error),
    #[error(transparent)]
    Transport(#[from] hyper::Error),
    #[error(transparent)]
    Deadline(#[from] tokio::time::error::Elapsed),
    #[error("echo response did not use HTTP/2")]
    Protocol,
    #[error("echo response status {0} is not 200 OK")]
    Status(StatusCode),
    #[error("echo response contained different bytes ({actual} bytes, expected {expected})")]
    Body { actual: usize, expected: usize },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn cases() -> impl Iterator<Item = Case> {
    [1, 1024].into_iter().flat_map(|payload_kib| [(1, Contention::Idle), (64, Contention::Idle), (64, Contention::Busy)].map(|(clients, contention)| Case { payload_kib, clients, contention }))
}

pub fn measure_native<S>(
    measure: impl Fn(&Fixture) -> Result<(u64, S), Failure>,
    report: impl Fn(&str, u64, &[S]) -> Result<NativeReport, BenchError>,
    options: &NativeOptions,
) -> Result<(), Failure> {
    let reports = cases()
        .filter(|case| options.matches(&case.name()))
        .map(|case| {
            let fixture = Fixture::new(case);
            let expected = fixture.run()?;
            let samples = repeat_with(|| {
                let (actual, sample) = measure(&fixture)?;
                assert_digest(expected, actual)?;
                Ok::<_, Failure>(sample)
            })
            .take(NATIVE_SAMPLES)
            .collect::<Result<Vec<_>, _>>()?;
            Ok::<_, Failure>(report(&case.name(), expected, &samples)?)
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(options.write(&reports)?)
}

fn aggregate(values: impl IntoIterator<Item = u64>) -> u64 { digest(&values.into_iter().flat_map(u64::to_le_bytes).collect::<Vec<_>>()) }

async fn contend(ended: CancellationToken) {
    while !ended.is_cancelled() {
        yield_now().await;
    }
}

async fn client(address: SocketAddr, index: usize, payloads: Vec<Bytes>) -> Result<(usize, Vec<u64>), Failure> {
    let (sender, drive) = handshake(TokioExecutor::new(), TokioIo::new(TcpStream::connect(address).await?)).await?;
    let exercise = async move { join_all(payloads.into_iter().map(|body| exchange(sender.clone(), address, body))).await.into_iter().collect::<Result<Vec<_>, Failure>>() };
    let (driven, verified) = tokio::join!(drive, exercise);
    driven?;
    Ok((index, verified?))
}

async fn exchange(mut sender: SendRequest<Full<Bytes>>, address: SocketAddr, payload: Bytes) -> Result<u64, Failure> {
    let request = Request::builder().method(Method::POST).version(Version::HTTP_2).uri(format!("http://{address}/echo")).header(HOST, address.to_string()).body(Full::new(payload.clone()))?;
    let response = sender.send_request(request).await?;
    (response.version() == Version::HTTP_2).then_some(()).ok_or(Failure::Protocol)?;
    (response.status() == StatusCode::OK).then_some(()).ok_or_else(|| Failure::Status(response.status()))?;
    let body = response.into_body().collect().await?.to_bytes();
    (body == payload).then_some(()).ok_or(Failure::Body { actual: body.len(), expected: payload.len() })?;
    Ok(digest(&body))
}
