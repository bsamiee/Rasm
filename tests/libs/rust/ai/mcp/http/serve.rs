use core::assert_matches;
use core::future::pending;
use core::iter::repeat_n;
use core::pin::pin;
use core::task::Poll;
use core::time::Duration;

use axum::Router;
use futures::{StreamExt as _, poll, stream};
use http::uri::Authority;
use rasm_mcp::http::{ServeError, Stage, bind, serve};
use rstest::rstest;
use sysexits::ExitCode;
use tokio::sync::{Notify, oneshot};
use tokio::time::{self, Instant};
use tokio_util::sync::CancellationToken;

use crate::errors::Failure;

// --- [MODULES] -------------------------------------------------------------------------

mod lifecycle;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn assert_abandoned(result: Result<(), ServeError>, stage: Stage, deadline: Option<Duration>) {
    match deadline {
        Some(expected) => assert_matches!(&result, Err(ServeError::Expired { stage: actual, grace }) if *actual == stage && *grace == expected),
        None => assert_matches!(&result, Err(ServeError::Interrupted { stage: actual }) if *actual == stage),
    }
    assert_eq!(result.map_err(ExitCode::from), Err(ExitCode::TempFail));
}

// --- [FIXTURES] ------------------------------------------------------------------------

const DRAIN: Duration = Duration::from_secs(7);
const GRACE: Duration = Duration::from_secs(20);
const LOOPBACK: Authority = Authority::from_static("127.0.0.1");

fn observing(router: impl FnOnce() -> Router) -> (impl FnOnce(CancellationToken) -> Router, oneshot::Receiver<CancellationToken>) {
    let (send, receive) = oneshot::channel();
    let build = move |closing| {
        assert_matches!(send.send(closing), Ok(()));
        router()
    };
    (build, receive)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SHUTDOWN_REQUESTS]

#[tokio::test(start_paused = true)]
async fn request_stream_eof_before_ended_is_not_polled_again() -> Result<(), Failure> {
    let listeners = bind(LOOPBACK, 0).await?;
    let exhausted = Notify::new();
    let result = serve(
        listeners,
        |_| Router::new(),
        exhausted.notified(),
        time::sleep(DRAIN),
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

#[rstest]
#[case::single_request_finishes_drain(Some(DRAIN))]
#[case::second_request_interrupts_drain(None)]
#[tokio::test(start_paused = true)]
async fn shutdown_requests_after_ended(#[case] drain_duration: Option<Duration>) -> Result<(), Failure> {
    let listeners = bind(LOOPBACK, 0).await?;
    let draining = Notify::new();
    let result = serve(
        listeners,
        |_| Router::new(),
        async {},
        async {
            draining.notify_one();
            match drain_duration {
                Some(duration) => time::sleep(duration).await,
                None => pending().await,
            }
        },
        stream::once(draining.notified()).chain(stream::iter(repeat_n((), usize::from(drain_duration.is_none())))),
        GRACE,
    )
    .await;
    match drain_duration {
        Some(_) => assert_matches!(result, Ok(()), "ended does not count as a shutdown request"),
        None => assert_abandoned(result, Stage::Drain, None),
    }
    Ok(())
}

// --- [CANCELLATION]

#[rstest]
#[case::expiry(Some(GRACE))]
#[case::second_request(None)]
#[tokio::test(start_paused = true)]
async fn failed_drain_cancels_router_token(#[case] deadline: Option<Duration>) -> Result<(), Failure> {
    let listeners = bind(LOOPBACK, 0).await?;
    let (router, receive) = observing(Router::new);
    let started = Instant::now();
    let result = serve(listeners, router, pending(), pending(), stream::iter(repeat_n((), 1 + usize::from(deadline.is_none()))), GRACE).await;
    assert_abandoned(result, Stage::Drain, deadline);
    assert_eq!(started.elapsed(), deadline.unwrap_or_default());
    assert!(receive.await?.is_cancelled(), "router token is cancelled when serve abandons the drain");
    Ok(())
}

#[tokio::test]
async fn dropping_the_server_future_cancels_router_token() -> Result<(), Failure> {
    let listeners = bind(LOOPBACK, 0).await?;
    let (router, receive) = observing(Router::new);
    let closing = {
        let mut service = pin!(serve(listeners, router, pending(), pending(), stream::pending::<()>(), GRACE));
        assert_matches!(poll!(&mut service), Poll::Pending);
        let closing = receive.await?;
        assert!(!closing.is_cancelled(), "the server remains open while its future is pending");
        closing
    };
    assert!(closing.is_cancelled(), "dropping serve must not orphan router cancellation");
    Ok(())
}
