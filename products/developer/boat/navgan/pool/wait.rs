use core::cell::Cell;
use core::ops::ControlFlow;
use core::time::Duration;
use std::rc::Rc;
use std::time::Instant;
use std::{env, thread};

use backon::{BlockingRetryable as _, ConstantBuilder, ExponentialBuilder};
use jiff::{SignedDuration, Unit};
use rasm_boat::{BusyReason, ErrorKind, ProviderError};

// --- [VALUES] --------------------------------------------------------------------------

const LONGEST_DELAY: Duration = Duration::from_secs(10);

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn poll_interval() -> Duration { env::var("BOATPARTY_POLL_MS").ok().and_then(|value| value.trim().parse().ok()).map_or(Duration::from_secs(1), Duration::from_millis) }

pub(super) fn seconds(duration: Duration) -> SignedDuration { SignedDuration::try_from(duration).map_or(SignedDuration::MAX, |duration| duration.round(Unit::Second).unwrap_or(duration)) }

pub(super) fn settle<S, T, E>(state: S, step: &mut impl FnMut(S) -> Result<ControlFlow<T, S>, E>) -> Result<T, E> {
    match step(state)? {
        ControlFlow::Break(ready) => Ok(ready),
        ControlFlow::Continue(next) => become settle(next, step),
    }
}

pub(crate) fn retry_for<T>(limit: Duration, retryable: impl Fn(&ErrorKind) -> bool, call: impl FnMut() -> Result<T, ProviderError>) -> Result<T, ProviderError> {
    let end = Instant::now() + limit;
    let shortest = poll_interval();
    let stated = Rc::new(Cell::new(None));
    let slept = Rc::clone(&stated);
    call.retry(ExponentialBuilder::new().with_min_delay(shortest).with_max_delay(shortest.saturating_mul(16).min(LONGEST_DELAY)).without_max_times())
        .when(|error: &ProviderError| {
            stated.set(error.kind().retry_after());
            retryable(error.kind()) && Instant::now() + stated.get().unwrap_or_default().min(LONGEST_DELAY) < end
        })
        .sleep(move |delay| thread::sleep(slept.get().unwrap_or(delay).clamp(shortest.min(Duration::from_millis(100)), LONGEST_DELAY)))
        .call()
}

pub(crate) fn retry<T>(call: impl FnMut() -> Result<T, ProviderError>) -> Result<T, ProviderError> { retry_for(Duration::from_mins(1), transient, call) }

pub(crate) fn until<T, E>(limit: Duration, mut look: impl FnMut() -> Result<Option<T>, E>) -> Result<Option<T>, E> {
    let end = Instant::now() + limit;
    (|| look().map_err(Some)?.ok_or(None))
        .retry(ConstantBuilder::new().with_delay(poll_interval()).without_max_times())
        .when(|failure| failure.is_none() && Instant::now() < end)
        .call()
        .map_or_else(|failure| failure.map_or(Ok(None), Err), |found| Ok(Some(found)))
}

pub(crate) const fn transient(kind: &ErrorKind) -> bool { matches!(kind, ErrorKind::Transport | ErrorKind::Server | ErrorKind::RequestRateLimited { .. }) }

pub(super) const fn ssh_not_ready(kind: &ErrorKind) -> bool {
    transient(kind) || matches!(kind, ErrorKind::NotRunning | ErrorKind::Busy { reason: BusyReason::Preparing | BusyReason::Starting | BusyReason::Resuming, .. })
}
