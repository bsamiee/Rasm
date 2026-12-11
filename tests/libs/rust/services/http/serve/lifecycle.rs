use core::assert_matches;
use core::net::SocketAddr;
use core::pin::pin;
use core::time::Duration;

use axum::Router;
use axum::routing::get;
use bytes::Bytes;
use futures::future::join_all;
use futures::stream;
use http::{StatusCode, Uri, Version};
use http_body_util::{BodyExt as _, Empty};
use hyper_util::client::legacy::Client;
use hyper_util::client::legacy::connect::HttpConnector;
use hyper_util::rt::TokioExecutor;
use rasm_http::{HttpError, Stage, bind, serve};
use rstest::rstest;
use sysexits::ExitCode;
use tokio::sync::{mpsc, oneshot};
use tokio::time::{self, Instant};
use tokio_stream::wrappers::UnboundedReceiverStream;
use tokio_util::sync::CancellationToken;
use validated::Validated;

use super::GRACE;
use crate::Failure;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Trigger {
    Request,
    Ended,
}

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
        join_all(addresses.into_iter().map(async |address| {
            assert_eq!(exchange(&client, address, "/probe").await?, (Version::HTTP_11, StatusCode::OK, Bytes::from_static(b"still serving")), "{address}");
            Ok::<_, Failure>(())
        }))
        .await
        .into_iter()
        .collect::<Validated<(), Failure>>()
        .ok()
        .map_err(Failure::from)
    };
    let (outcome, verified) = time::timeout(GRACE, async { tokio::join!(server, exercise) }).await?;
    verified?;
    outcome?;
    Ok(())
}

#[rstest]
#[case::http1_requested(Version::HTTP_11, Trigger::Request)]
#[case::http2_ended(Version::HTTP_2, Trigger::Ended)]
#[tokio::test]
async fn drain_precedes_closing_and_in_flight_request_completes(#[case] version: Version, #[case] trigger: Trigger) -> Result<(), Failure> {
    let listeners = bind("127.0.0.1".parse()?, 0).await?;
    let address = listeners.first().0;
    let gate = Gate::default();
    let ended = CancellationToken::new();
    let drain_entered = CancellationToken::new();
    let drain_completed = CancellationToken::new();
    let finished = CancellationToken::new();
    let (requests, receive) = mpsc::unbounded_channel();
    let (send_closing, receive_closing) = oneshot::channel();
    let client = client(version);
    let server = async {
        let result = serve(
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
        .await;
        finished.cancel();
        result
    };
    let exercise = async {
        let _ended = ended.drop_guard_ref();
        let _drain = drain_completed.drop_guard_ref();
        let _release = gate.release.drop_guard_ref();
        let closing: CancellationToken = receive_closing.await?;
        let mut request = pin!(exchange(&client, address, "/held"));
        let premature = tokio::select! {
            answered = &mut request => Some(answered?),
            () = gate.entered.cancelled() => None,
        };
        assert_eq!(premature, None, "the request remains in flight before shutdown begins");
        assert!(!closing.is_cancelled(), "closing is not signaled while normal requests are being served");
        match trigger {
            Trigger::Request => requests.send(())?,
            Trigger::Ended => ended.cancel(),
        }
        drain_entered.cancelled().await;
        assert!(!closing.is_cancelled(), "closing must follow completion of the drain");
        assert_eq!(exchange(&client, address, "/probe").await?, (version, StatusCode::OK, Bytes::from_static(b"still serving")));
        drain_completed.cancel();
        closing.cancelled().await;
        assert!(!finished.is_cancelled(), "serve must wait for in-flight requests after closing");
        gate.release.cancel();
        request.await
    };
    let (served, response) = time::timeout(GRACE, async { tokio::join!(server, exercise) }).await?;
    assert_eq!(response?, (version, StatusCode::ACCEPTED, Bytes::from_static(b"held request completed")));
    served?;
    Ok(())
}

async fn abandoned_server(version: Version, after_drain: impl FnOnce(&mpsc::UnboundedSender<()>) -> Result<(), Failure>) -> Result<(Result<(), HttpError>, Duration, Duration), Failure> {
    const DRAIN: Duration = Duration::from_secs(7);
    const TIMER_RESOLUTION: Duration = Duration::from_millis(1);
    let listeners = bind("127.0.0.1".parse()?, 0).await?;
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
        let closing: CancellationToken = receive_closing.await?;
        let premature = tokio::select! {
            answered = &mut request => Some(answered?),
            () = gate.entered.cancelled() => None,
        };
        assert_eq!(premature, None, "the request must be in flight before beginning shutdown");
        time::pause();
        let started = Instant::now();
        requests.send(())?;
        closing.cancelled().await;
        let drained = started.elapsed();
        assert!((DRAIN..=DRAIN + TIMER_RESOLUTION).contains(&drained), "the drain spent {drained:?}; expected {DRAIN:?} at Tokio's millisecond timer resolution");
        after_drain(&requests)?;
        Ok::<_, Failure>((started, drained))
    };
    let (result, coordinated) = time::timeout(GRACE * 3, async { tokio::join!(server, coordination) }).await?;
    let (started, drained) = coordinated?;
    Ok((result, started.elapsed(), drained))
}

#[tokio::test]
async fn server_stage_expires_after_the_remaining_grace() -> Result<(), Failure> {
    let (result, elapsed, _) = abandoned_server(Version::HTTP_11, |_| Ok(())).await?;
    assert_matches!(&result, Err(HttpError::Expired { stage: Stage::Server, grace }) if *grace == GRACE);
    assert!((GRACE..=GRACE + Duration::from_millis(1)).contains(&elapsed), "shutdown spent {elapsed:?}; the deadline {GRACE:?} bounds both phases combined");
    assert_eq!(result.map_err(ExitCode::from), Err(ExitCode::TempFail));
    Ok(())
}

#[tokio::test]
async fn second_request_abandons_the_server_stage_immediately() -> Result<(), Failure> {
    let (result, elapsed, drained) = abandoned_server(Version::HTTP_2, |requests| Ok(requests.send(())?)).await?;
    assert_matches!(&result, Err(HttpError::Interrupted { stage: Stage::Server }));
    assert_eq!(elapsed, drained);
    assert_eq!(result.map_err(ExitCode::from), Err(ExitCode::TempFail));
    Ok(())
}
