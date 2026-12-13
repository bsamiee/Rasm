use core::assert_matches;
use core::future::pending;
use core::pin::pin;
use core::task::Poll;
use core::time::Duration;

use axum::Router;
use futures::{StreamExt as _, poll, stream};
use rasm_http::{HttpError, Stage, bind, serve};
use sysexits::ExitCode;
use tokio::sync::{Notify, oneshot};
use tokio::time::{self, Instant};

use crate::Failure;

// --- [CONSTANTS] -----------------------------------------------------------------------

const GRACE: Duration = Duration::from_secs(20);

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test(start_paused = true)]
async fn draining_expiry_cancels_router_token_and_returns_drain_failure() -> Result<(), Failure> {
    let listeners = bind("127.0.0.1".parse()?, 0).await?;
    let (send, receive) = oneshot::channel();
    let started = Instant::now();
    let result = serve(
        listeners,
        |closing| {
            assert_matches!(send.send(closing), Ok(()));
            Router::new()
        },
        pending(),
        pending(),
        stream::iter([()]),
        GRACE,
    )
    .await;
    assert_matches!(&result, Err(HttpError::Expired { stage: Stage::Drain, grace }) if *grace == GRACE);
    assert_eq!(result.map_err(ExitCode::from), Err(ExitCode::TempFail));
    assert_eq!(started.elapsed(), GRACE);
    assert!(receive.await?.is_cancelled(), "router token must be cancelled when the drain deadline abandons serve");
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn request_stream_eof_before_ended_is_not_polled_again() -> Result<(), Failure> {
    let listeners = bind("127.0.0.1".parse()?, 0).await?;
    let exhausted = Notify::new();
    let result = serve(
        listeners,
        |_| Router::new(),
        exhausted.notified(),
        time::sleep(Duration::from_secs(1)),
        stream::unfold((), async |()| {
            exhausted.notify_one();
            None::<((), ())>
        }),
        GRACE,
    )
    .await;
    assert_matches!(result, Ok(()));
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn second_request_interrupts_the_drain_and_cancels_the_router() -> Result<(), Failure> {
    let listeners = bind("127.0.0.1".parse()?, 0).await?;
    let (send, receive) = oneshot::channel();
    let started = Instant::now();
    let result = serve(
        listeners,
        |closing| {
            assert_matches!(send.send(closing), Ok(()));
            Router::new()
        },
        pending(),
        pending(),
        stream::iter([(), ()]),
        GRACE,
    )
    .await;
    assert_matches!(&result, Err(HttpError::Interrupted { stage: Stage::Drain }));
    assert_eq!(result.map_err(ExitCode::from), Err(ExitCode::TempFail));
    assert_eq!(started.elapsed(), Duration::ZERO);
    assert!(receive.await?.is_cancelled(), "the router's token is cancelled on interruption as well as expiry");
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn ended_does_not_count_as_the_first_shutdown_request() -> Result<(), Failure> {
    let listeners = bind("127.0.0.1".parse()?, 0).await?;
    let draining = Notify::new();
    let result = serve(
        listeners,
        |_| Router::new(),
        async {},
        async {
            draining.notify_one();
            time::sleep(Duration::from_secs(1)).await;
        },
        stream::once(draining.notified()),
        GRACE,
    )
    .await;
    assert_matches!(result, Ok(()));
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn two_requests_after_ended_interrupt_the_drain() -> Result<(), Failure> {
    let listeners = bind("127.0.0.1".parse()?, 0).await?;
    let draining = Notify::new();
    let result = serve(
        listeners,
        |_| Router::new(),
        async {},
        async {
            draining.notify_one();
            pending::<()>().await;
        },
        stream::once(draining.notified()).chain(stream::iter([()])),
        GRACE,
    )
    .await;
    assert_matches!(&result, Err(HttpError::Interrupted { stage: Stage::Drain }));
    assert_eq!(result.map_err(ExitCode::from), Err(ExitCode::TempFail));
    Ok(())
}

#[tokio::test]
async fn dropping_the_server_future_cancels_router_token() -> Result<(), Failure> {
    let listeners = bind("127.0.0.1".parse()?, 0).await?;
    let (send, receive) = oneshot::channel();
    let closing = {
        let mut service = pin!(serve(
            listeners,
            |closing| {
                assert_matches!(send.send(closing), Ok(()));
                Router::new()
            },
            pending(),
            pending(),
            stream::pending::<()>(),
            GRACE,
        ));
        assert_matches!(poll!(&mut service), Poll::Pending);
        let closing: tokio_util::sync::CancellationToken = receive.await?;
        assert!(!closing.is_cancelled(), "the server remains open while its future is pending");
        closing
    };
    assert!(closing.is_cancelled(), "dropping serve must not orphan router cancellation");
    Ok(())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod lifecycle;
