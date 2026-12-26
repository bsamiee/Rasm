use core::ops::ControlFlow::{self, Break, Continue};
use core::time::Duration;
use std::{env, thread};

use backon::{BackoffBuilder as _, BlockingRetryable as _, ConstantBuilder, ExponentialBuilder};
use jiff::SignedDuration;
use rasm_boat::{ErrorKind, ProviderError};
use tokio::time::Instant;

use crate::output;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn poll_interval() -> Duration {
    let interval = env::var_os("BOATPARTY_POLL_MS").map(|value| u64::from_ascii_bytes(value.as_encoded_bytes().trim_ascii()).map(Duration::from_millis));
    match interval {
        Some(Ok(delay)) => delay,
        Some(Err(error)) => {
            output::note(format_args!("invalid BOATPARTY_POLL_MS ({error}), using one second"));
            Duration::from_secs(1)
        }
        None => Duration::from_secs(1),
    }
}

pub(super) const fn seconds(duration: Duration) -> SignedDuration {
    let rounded = duration.saturating_add(Duration::from_millis(500)).as_secs();
    SignedDuration::from_secs(rounded.saturating_cast())
}

pub(crate) fn settle<S, T, E>(state: S, step: &mut impl FnMut(S) -> Result<ControlFlow<T, S>, E>) -> Result<T, E> {
    match step(state)? {
        Break(ready) => Ok(ready),
        Continue(next) => become settle(next, step),
    }
}

pub(super) fn retry_with<S, T, E>(limit: Duration, initial: S, mut call: impl FnMut(&S) -> Result<T, E>, retry: impl Fn(S, &E) -> Option<(S, Option<Duration>)>) -> Result<T, E> {
    const LONGEST: Duration = Duration::from_secs(10);
    let end = Instant::now() + limit;
    let shortest = poll_interval();
    let mut delays = ExponentialBuilder::new().with_min_delay(shortest).with_max_delay(shortest.saturating_mul(16).min(LONGEST)).without_max_times().build();
    settle(initial, &mut |state| match call(&state) {
        Ok(ready) => Ok(Break(ready)),
        Err(error) => {
            let retrying = retry(state, &error).zip(delays.next()).map(|((next, stated), delay)| (next, stated.unwrap_or(delay).clamp(shortest.min(Duration::from_millis(100)), LONGEST)));
            let (next, delay) = retrying.filter(|&(_, delay)| Instant::now() + delay < end).ok_or(error)?;
            thread::sleep(delay);
            Ok(Continue(next))
        }
    })
}

pub(crate) fn retry_for<T>(limit: Duration, retryable: impl Fn(&ErrorKind) -> bool, mut call: impl FnMut() -> Result<T, ProviderError>) -> Result<T, ProviderError> {
    retry_with(limit, (), |()| call(), |(), error| retryable(error.kind()).then(|| ((), error.retry_after())))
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

pub(crate) const fn transient(kind: &ErrorKind) -> bool {
    match kind {
        ErrorKind::Transport | ErrorKind::Server | ErrorKind::RequestRateLimited => true,
        ErrorKind::RateLimited { .. }
        | ErrorKind::AtCapacity
        | ErrorKind::ConcurrencyLimit
        | ErrorKind::MemberLimit
        | ErrorKind::Billing
        | ErrorKind::TrialLimit
        | ErrorKind::MemberCap
        | ErrorKind::NotFound
        | ErrorKind::Busy { .. }
        | ErrorKind::NotRunning
        | ErrorKind::Unauthorized
        | ErrorKind::ActionForbidden(_)
        | ErrorKind::SandboxForbidden
        | ErrorKind::KeyExpired
        | ErrorKind::OrganizationForbidden
        | ErrorKind::Forbidden
        | ErrorKind::Conflict
        | ErrorKind::InvalidRequest
        | ErrorKind::InvalidResponse
        | ErrorKind::Unknown => false,
    }
}
