use core::assert_matches;
use core::net::SocketAddr;
use core::pin::{Pin, pin};
use core::time::Duration;

use axum::Router;
use axum::routing::get;
use bytes::Bytes;
use futures::{FutureExt as _, future, stream};
use http::{StatusCode, Uri, Version};
use http_body_util::{BodyExt as _, Empty};
use hyper_util::client::legacy::Client;
use hyper_util::client::legacy::connect::HttpConnector;
use hyper_util::rt::TokioExecutor;
use rasm_mcp::http::{ServeError, Stage, bind, serve};
use rstest::rstest;
use sysexits::ExitCode;
use tokio::sync::{mpsc, oneshot};
use tokio::time::{self, Instant};
use tokio_stream::wrappers::UnboundedReceiverStream;
use tokio_util::sync::CancellationToken;
use validated::Validated;

use super::{DRAIN, GRACE, LOOPBACK};
use crate::Failure;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Trigger {
    Request,
    Ended,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIMER_RESOLUTION: Duration = Duration::from_millis(1);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Default)]
struct Gate {
    entered: CancellationToken,
    release: CancellationToken,
}

impl Gate {
    fn router(&self) -> Router {
        let gate = self.clone();
        Router::new()
            .route(
                "/held",
                get(async move || {
                    gate.entered.cancel();
                    gate.release.cancelled().await;
                    (StatusCode::ACCEPTED, "held request completed")
                }),
            )
            .route("/probe", get(async || (StatusCode::OK, "still serving")))
    }

    async fn entered(&self, request: Pin<&mut impl Future<Output = Result<(Version, StatusCode, Bytes), Failure>>>) -> Result<(), Failure> {
        let premature = tokio::select! {
            answered = request => Some(answered?),
            () = self.entered.cancelled() => None,
        };
        assert_eq!(premature, None, "the request remains in flight before shutdown begins");
        Ok(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn client(version: Version) -> Client<HttpConnector, Empty<Bytes>> { Client::builder(TokioExecutor::new()).http2_only(version == Version::HTTP_2).build_http() }

async fn exchange(client: &Client<HttpConnector, Empty<Bytes>>, address: SocketAddr, path: &str) -> Result<(Version, StatusCode, Bytes), Failure> {
    let uri: Uri = format!("http://{address}{path}").parse()?;
    let response = client.get(uri).await?;
    Ok((response.version(), response.status(), response.into_body().collect().await?.to_bytes()))
}

#[tokio::test]
async fn every_bound_address_serves_the_router() -> Result<(), Failure> {
    let listeners = bind("localhost".parse()?, 0).await?;
    let addresses = listeners.iter().map(|(address, _)| *address).collect::<Vec<_>>();
    let ended = CancellationToken::new();
    let client = client(Version::HTTP_11);
    let server = serve(listeners, |_| Gate::default().router(), ended.cancelled(), async {}, stream::empty::<()>(), GRACE);
    let exercise = async {
        let _ended = ended.drop_guard_ref();
        future::join_all(addresses.iter().map(|&address| exchange(&client, address, "/probe"))).await.into_iter().collect::<Validated<Vec<_>, Failure>>().ok().map_err(Failure::from)
    };
    let (outcome, answers) = time::timeout(GRACE, future::join(server, exercise)).await?;
    assert_eq!(answers?, vec![(Version::HTTP_11, StatusCode::OK, Bytes::from_static(b"still serving")); addresses.len()], "probes of {addresses:?}");
    Ok(outcome?)
}

#[rstest]
#[case::http1_requested(Version::HTTP_11, Trigger::Request)]
#[case::http2_ended(Version::HTTP_2, Trigger::Ended)]
#[tokio::test]
async fn drain_precedes_closing_and_in_flight_request_completes(#[case] version: Version, #[case] trigger: Trigger) -> Result<(), Failure> {
    let listeners = bind(LOOPBACK, 0).await?;
    let address = listeners.first().0;
    let gate = Gate::default();
    let ended = CancellationToken::new();
    let drain_entered = CancellationToken::new();
    let drain_completed = CancellationToken::new();
    let finished = CancellationToken::new();
    let (requests, receive) = mpsc::unbounded_channel();
    let (send_closing, receive_closing) = oneshot::channel();
    let client = client(version);
    let server = serve(
        listeners,
        |closing| {
            assert_matches!(send_closing.send(closing), Ok(()));
            gate.router()
        },
        ended.cancelled(),
        async {
            drain_entered.cancel();
            drain_completed.cancelled().await;
        },
        UnboundedReceiverStream::new(receive),
        GRACE,
    )
    .inspect(|_| finished.cancel());
    let exercise = async {
        let _ended = ended.drop_guard_ref();
        let _drain = drain_completed.drop_guard_ref();
        let _release = gate.release.drop_guard_ref();
        let closing = receive_closing.await?;
        let mut request = pin!(exchange(&client, address, "/held"));
        gate.entered(request.as_mut()).await?;
        assert!(!closing.is_cancelled(), "closing is not signaled while normal requests are being served");
        assert_eq!(exchange(&client, address, "/probe").await?, (version, StatusCode::OK, Bytes::from_static(b"still serving")));
        match trigger {
            Trigger::Request => requests.send(())?,
            Trigger::Ended => ended.cancel(),
        }
        drain_entered.cancelled().await;
        assert!(!closing.is_cancelled(), "closing must follow completion of the drain");
        drain_completed.cancel();
        closing.cancelled().await;
        assert!(!finished.is_cancelled(), "serve must wait for in-flight requests after closing");
        gate.release.cancel();
        request.await
    };
    let (served, response) = time::timeout(GRACE, future::join(server, exercise)).await?;
    assert_eq!(response?, (version, StatusCode::ACCEPTED, Bytes::from_static(b"held request completed")));
    Ok(served?)
}

#[rstest]
#[case::expires_after_remaining_grace(Version::HTTP_11, Some(GRACE))]
#[case::second_request_interrupts_immediately(Version::HTTP_2, None)]
#[tokio::test]
async fn abandoned_server(#[case] version: Version, #[case] deadline: Option<Duration>) -> Result<(), Failure> {
    let listeners = bind(LOOPBACK, 0).await?;
    let address = listeners.first().0;
    let gate = Gate::default();
    let _release = gate.release.drop_guard_ref();
    let ended = CancellationToken::new();
    let (requests, receive) = mpsc::unbounded_channel();
    let (send_closing, receive_closing) = oneshot::channel();
    let client = client(version);
    let server = serve(
        listeners,
        |closing| {
            assert_matches!(send_closing.send(closing), Ok(()));
            gate.router()
        },
        ended.cancelled(),
        async { time::sleep(DRAIN).await },
        UnboundedReceiverStream::new(receive),
        GRACE,
    );
    let mut request = pin!(exchange(&client, address, "/held"));
    let coordination = async {
        let _ended = ended.drop_guard_ref();
        let closing = receive_closing.await?;
        gate.entered(request.as_mut()).await?;
        time::pause();
        let started = Instant::now();
        requests.send(())?;
        closing.cancelled().await;
        let drained = started.elapsed();
        assert!((DRAIN..=DRAIN + TIMER_RESOLUTION).contains(&drained), "the drain spent {drained:?}; expected {DRAIN:?} at Tokio's millisecond timer resolution");
        deadline.is_none().then(|| requests.send(())).transpose()?;
        Ok::<_, Failure>((started, drained))
    };
    let (result, coordinated) = time::timeout(GRACE * 3, future::join(server, coordination)).await?;
    let (started, drained) = coordinated?;
    let elapsed = started.elapsed();
    match deadline {
        Some(expected) => {
            assert_matches!(&result, Err(ServeError::Expired { stage: Stage::Server, grace }) if *grace == expected);
            assert!((expected..=expected + TIMER_RESOLUTION).contains(&elapsed), "shutdown spent {elapsed:?}; the deadline {expected:?} bounds both phases combined");
        }
        None => {
            assert_matches!(&result, Err(ServeError::Interrupted { stage: Stage::Server }));
            assert_eq!(elapsed, drained);
        }
    }
    assert_eq!(result.map_err(ExitCode::from), Err(ExitCode::TempFail));
    Ok(())
}
