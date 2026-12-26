use core::time::Duration;

use jiff::Timestamp;
use rasm_boat::{AccountLimits, ErrorKind, Provider, ProviderError, WindowUsage};
use serde::{Deserialize, Serialize};

use super::{PoolError, millis, wait};
use crate::state::Store;
use crate::{output, system};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct LimitsCache {
    pub(crate) fetched_at: u64,
    pub(crate) minute: Option<WindowUsage>,
    pub(crate) hour: Option<WindowUsage>,
    pub(crate) day: Option<WindowUsage>,
    pub(crate) running: u64,
    pub(crate) max_running: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) next_start_mills: Option<u64>,
}

impl LimitsCache {
    fn new(limits: AccountLimits, fetched_at: u64) -> Self {
        let starts = limits.starts.unwrap_or_default();
        Self {
            fetched_at,
            minute: starts.minute,
            hour: starts.hour,
            day: starts.day,
            running: limits.active_sandboxes,
            max_running: limits.max_active_sandboxes,
            next_start_mills: limits.next_start_dollars.and_then(|dollars| num_traits::cast((dollars * 1000.0).round())),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn start<T>(store: &Store, provider: &Provider, call: impl FnOnce() -> Result<T, ProviderError>) -> Result<(T, bool), PoolError> {
    let held = store.load()?.limits_cache.filter(|limits| system::now_ms().saturating_sub(limits.fetched_at) < millis(Duration::from_mins(3)));
    let paid = held.or_else(|| refresh(store, provider)).is_some_and(|limits| limits.next_start_mills > Some(0));
    match call() {
        Err(reason) if let ErrorKind::RateLimited { next_start_at, .. } = *reason.kind() => {
            let now = Timestamp::now();
            let next = next_start_at.filter(|&at| at > now);
            let delay = reason.retry_after().or_else(|| next.map(|at| at.duration_since(now).unsigned_abs())).unwrap_or(Duration::from_secs(30));
            let until = system::milliseconds(now).saturating_add(millis(delay));
            store.update(|project| project.starts_free_at = project.starts_free_at.max(Some(until)))?;
            Err(PoolError::StartsSpent { reason, frees_in: wait::seconds(delay) })
        }
        result => result.map(|created| (created, paid)).map_err(PoolError::from),
    }
}

pub(crate) fn refresh(store: &Store, provider: &Provider) -> Option<LimitsCache> {
    let requested_at = system::now_ms();
    match provider.limits() {
        Ok(limits) => {
            let cache = LimitsCache::new(limits, requested_at);
            let updated = store.update(|pool| {
                let current = pool.limits_cache.take().filter(|held| held.fetched_at > requested_at).unwrap_or(cache);
                pool.limits_cache = Some(current.clone());
                current
            });
            match updated {
                Ok(current) => Some(current),
                Err(error) => {
                    output::note(format_args!("could not store the account limits: {error}"));
                    None
                }
            }
        }
        Err(error) => {
            output::note(format_args!("could not read the account limits: {error}"));
            None
        }
    }
}
