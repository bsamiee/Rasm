use core::ops::ControlFlow::{self, Break, Continue};
use core::time::Duration;
use std::env;

use jiff::SignedDuration;
use rasm_boat::{ProviderError, Wait};

use crate::output;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn poll_interval() -> Duration {
    env::var_os("NAVGAN_POLL_MS")
        .and_then(|value| u64::from_ascii_bytes(value.as_encoded_bytes().trim_ascii()).inspect_err(|error| output::note(format_args!("invalid NAVGAN_POLL_MS ({error}), using one second"))).ok())
        .map_or(Duration::from_secs(1), Duration::from_millis)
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

pub(crate) fn policy(timeout: Duration) -> Wait { Wait { timeout, interval: poll_interval(), max_interval: Duration::from_secs(10) } }

pub(crate) fn retry<T>(call: impl FnMut() -> Result<T, ProviderError>) -> Result<T, ProviderError> { policy(Duration::from_mins(1)).retry(call) }
