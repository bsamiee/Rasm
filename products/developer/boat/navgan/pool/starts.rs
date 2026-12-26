use core::time::Duration;

use jiff::Timestamp;
use rasm_boat::account::StartUsage;
use rasm_boat::{Client, ProviderError};
use serde::{Deserialize, Serialize};

use super::{PoolError, millis, wait};
use crate::state::Store;
use crate::{output, system};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct LimitsCache {
    fetched_at: u64,
    #[serde(flatten)]
    pub(crate) starts: StartUsage,
    pub(crate) running: u64,
    pub(crate) max_running: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    next_start_mills: Option<u64>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn start<T>(store: &Store, provider: &Client, call: impl FnOnce() -> Result<T, ProviderError>) -> Result<(T, bool), PoolError> {
    let held = store.load()?.limits_cache.filter(|limits| system::now_ms().saturating_sub(limits.fetched_at) < millis(Duration::from_mins(3)));
    let paid = held.or_else(|| refresh(store, provider)).is_some_and(|limits| limits.next_start_mills > Some(0));
    call().map(|created| (created, paid)).or_else(|reason| {
        let now = Timestamp::now();
        match reason.start_retry_delay(now, Duration::from_secs(30)) {
            Some(delay) => {
                let until = system::milliseconds(now).saturating_add(millis(delay));
                store.update(|project| project.starts_free_at = project.starts_free_at.max(Some(until)))?;
                Err(PoolError::StartsSpent { reason, frees_in: wait::seconds(delay) })
            }
            None => Err(PoolError::from(reason)),
        }
    })
}

pub(crate) fn refresh(store: &Store, provider: &Client) -> Option<LimitsCache> {
    let fetched_at = system::now_ms();
    let limits = provider.limits().inspect_err(|error| output::note(format_args!("could not read the account limits: {error}"))).ok()?;
    let cache = LimitsCache {
        fetched_at,
        starts: limits.starts.unwrap_or_default(),
        running: limits.active_sandboxes,
        max_running: limits.max_active_sandboxes,
        next_start_mills: limits.next_start_dollars.and_then(|dollars| num_traits::cast((dollars * 1000.0).round())),
    };
    store
        .update(|state| {
            let current = state.limits_cache.filter(|loaded| loaded.fetched_at > fetched_at).unwrap_or(cache);
            state.limits_cache = Some(current);
            current
        })
        .inspect_err(|error| output::note(format_args!("could not store the account limits: {error}")))
        .ok()
}
