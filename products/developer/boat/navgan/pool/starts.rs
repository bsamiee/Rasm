use core::time::Duration;

use jiff::Timestamp;
use rasm_boat::{AccountLimits, ErrorKind, Provider, ProviderError, WindowUsage};
use serde::{Deserialize, Serialize};

use super::{PoolError, millis, wait};
use crate::state::Store;
use crate::system;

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
            next_start_mills: limits.next_start_dollars.filter(|dollars| dollars.is_finite() && *dollars >= 0.0).and_then(|dollars| num_traits::cast((dollars * 1000.0).round())),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn start<T>(store: &Store, provider: &Provider, call: impl FnOnce() -> Result<T, ProviderError>) -> Result<(T, bool), PoolError> {
    let held = store.load()?.limits_cache.filter(|limits| system::now_ms().saturating_sub(limits.fetched_at) < millis(Duration::from_mins(3)));
    let paid = held.or_else(|| refresh(store, provider)).is_some_and(|limits| limits.next_start_mills > Some(0));
    let started = call();
    let now = Timestamp::now();
    let delay = started.as_ref().err().and_then(|error| match error.kind() {
        ErrorKind::RateLimited { next_start_at, retry_after, .. } =>
            Some(retry_after.or_else(|| next_start_at.and_then(|at| at.duration_since(now).try_into().ok())).unwrap_or(Duration::from_secs(30))),
        _ => None,
    });
    let now_ms = now.as_millisecond().max(0).unsigned_abs();
    store.update(|project| match (started.is_ok(), delay) {
        (true, _) => project.starts_free_at = project.starts_free_at.filter(|&until| until > now_ms),
        (false, Some(delay)) => project.starts_free_at = project.starts_free_at.max(Some(now_ms.saturating_add(millis(delay)))),
        (false, None) => {}
    })?;
    started.map(|sandbox| (sandbox, paid)).map_err(|error| match delay {
        Some(delay) => PoolError::StartsSpent { reason: error.to_string(), frees_in: wait::seconds(delay) },
        None => error.into(),
    })
}

pub(crate) fn refresh(store: &Store, provider: &Provider) -> Option<LimitsCache> {
    let requested_at = system::now_ms();
    let cache = LimitsCache::new(provider.limits().ok()?, requested_at);
    store.update(|pool| pool.limits_cache = pool.limits_cache.take().filter(|held| held.fetched_at > requested_at).or_else(|| Some(cache.clone()))).ok()?;
    Some(cache)
}
