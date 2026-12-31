use core::iter;
use core::ops::ControlFlow::{Break, Continue};
use core::time::Duration;
use std::thread;

use backon::{BackoffBuilder as _, ExponentialBuilder};
use tokio::time::Instant;

use crate::ProviderError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Wait {
    pub timeout: Duration,
    pub interval: Duration,
    pub max_interval: Duration,
}

impl Wait {
    pub fn until<T, E>(self, mut observe: impl FnMut(Self) -> Result<Option<T>, E>) -> Result<Option<T>, E> {
        let started = Instant::now();
        iter::chain([self], iter::from_fn(|| self.pause(started, self.interval))).find_map(|budget| observe(budget).transpose()).transpose()
    }

    pub fn retry<T>(self, call: impl FnMut() -> Result<T, ProviderError>) -> Result<T, ProviderError> { self.retry_if(call, ProviderError::is_transient) }

    pub fn retry_if<T>(self, mut call: impl FnMut() -> Result<T, ProviderError>, retry: impl Fn(&ProviderError) -> bool) -> Result<T, ProviderError> {
        self.retry_with((), |()| call(), |(), error| retry(error).then_some(()))
    }

    pub fn retry_with<S, T>(self, initial: S, mut call: impl FnMut(&S) -> Result<T, ProviderError>, retry: impl Fn(S, &ProviderError) -> Option<S>) -> Result<T, ProviderError> {
        let start = Instant::now();
        let mut pauses = ExponentialBuilder::new().with_min_delay(self.interval).with_max_delay(self.max_interval).without_max_times().build();
        let attempt = |state, backoff: Duration| match call(&state) {
            Ok(ready) => Break(Ok(ready)),
            Err(error) => {
                let delay = backoff.max(error.retry_after().unwrap_or_default());
                let next = retry(state, &error).filter(|_| self.pause(start, delay).is_some());
                next.map_or(Break(Err(error)), Continue)
            }
        };
        match pauses.try_fold(initial, attempt) {
            Break(result) => result,
            Continue(state) => call(&state),
        }
    }

    pub(super) fn remaining(self, started: Instant) -> Self { Self { timeout: self.timeout.saturating_sub(started.elapsed()), ..self } }

    pub(super) fn retry_while<A, T, E>(self, mut prepare: impl FnMut() -> Result<A, E>, mut call: impl FnMut(A) -> Result<T, ProviderError>, retry: impl Fn(&ProviderError) -> bool) -> Result<T, E>
    where E: From<ProviderError> {
        self.retry_if(|| prepare().map_or_else(|error| Ok(Err(error)), |input| call(input).map(Ok)), retry)?
    }

    fn pause(self, started: Instant, delay: Duration) -> Option<Self> {
        (delay < self.remaining(started).timeout).then(|| thread::sleep(delay))?;
        Some(self.remaining(started)).filter(|budget| !budget.timeout.is_zero())
    }
}
