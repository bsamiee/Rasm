use core::future::ready;
use core::mem;
use std::collections::{BTreeMap, VecDeque};
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use futures::{StreamExt as _, stream};
use jiff::{SignedDuration, Timestamp};
use tokio::time::Instant;
use tokio::{task, time};
use tokio_util::task::{AbortOnDropHandle, TaskTracker};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Ending {
    #[display("closed")]
    Closed,
    #[display("idle for {_0:#}")]
    Idle(SignedDuration),
}

#[derive(Debug)]
struct Store<K, V> {
    live: BTreeMap<K, (V, Instant, AbortOnDropHandle<()>)>,
    ended: VecDeque<(K, Ending, Timestamp)>,
}

impl<K: Ord, V> Store<K, V> {
    fn end(&mut self, handle: &K, by: Ending) -> Option<(V, Instant, AbortOnDropHandle<()>)> {
        const ENDED: usize = 64;
        let (registered, held) = self.live.remove_entry(handle)?;
        self.ended.push_front((registered, by, Timestamp::now()));
        self.ended.truncate(ENDED);
        Some(held)
    }

    fn missing(&self, handle: K, started: Timestamp) -> HandleError<K> {
        match self.ended.iter().find(|(ended, ..)| ended == &handle) {
            Some((_, by, at)) => HandleError::Ended { handle, by: *by, at: *at },
            None => HandleError::Unknown { handle, started },
        }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum HandleError<K> {
    #[error("{handle} ended at {at}, {by}")]
    Ended { handle: K, by: Ending, at: Timestamp },
    #[error("{handle} unknown to this process, which started at {started}")]
    Unknown { handle: K, started: Timestamp },
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct Handles<K, V> {
    store: Mutex<Store<K, V>>,
    started: Timestamp,
    retention: SignedDuration,
    tracker: TaskTracker,
}

impl<K, V> Handles<K, V>
where
    K: Copy + Ord + Send + 'static,
    V: Send + 'static,
{
    #[must_use]
    pub fn new(retention: SignedDuration, tracker: TaskTracker) -> Arc<Self> {
        Arc::new(Self { store: Mutex::new(Store { live: BTreeMap::new(), ended: VecDeque::new() }), started: Timestamp::now(), retention, tracker })
    }

    pub fn hold(self: &Arc<Self>, handle: K, value: V) {
        let expires = time::sleep(self.retention.unsigned_abs()).deadline();
        let idle = stream::unfold((Arc::downgrade(self), handle, expires), async |(handles, key, at)| {
            time::sleep_until(at).await;
            let held = handles.upgrade()?;
            let mut store = held.store.lock();
            let (_, deadline, expiry) = store.live.get(&key)?;
            (expiry.as_ref().id() == task::id()).then_some(())?;
            let deadline = *deadline;
            let ended = (deadline <= Instant::now()).then(|| store.end(&key, Ending::Idle(held.retention)));
            drop(store);
            ended.is_none().then_some(((), (handles, key, deadline)))
        });
        drop(self.store.with_mut(|store| store.live.insert(handle, (value, expires, AbortOnDropHandle::new(self.tracker.spawn(idle.for_each(ready)))))));
    }

    pub fn get(&self, handle: K) -> Result<V, HandleError<K>>
    where V: Clone {
        self.store.with_mut(|store| match store.live.get_mut(&handle) {
            Some((value, deadline, _)) => {
                *deadline = time::sleep(self.retention.unsigned_abs()).deadline();
                Ok(value.clone())
            }
            None => Err(store.missing(handle, self.started)),
        })
    }

    pub fn take(&self, handle: K) -> Result<V, HandleError<K>> {
        let taken = self.store.with_mut(|store| store.end(&handle, Ending::Closed).ok_or_else(|| store.missing(handle, self.started)));
        taken.map(|(value, ..)| value)
    }

    pub fn list(&self) -> Vec<(K, V)>
    where V: Clone {
        self.store.lock().live.iter().map(|(&handle, (value, ..))| (handle, value.clone())).collect()
    }

    pub fn drain(&self) -> impl Iterator<Item = (K, V)> + use<K, V> {
        let live = self.store.with_mut(|store| mem::take(&mut store.live));
        live.values().for_each(|(.., expiry)| expiry.abort());
        live.into_iter().map(|(handle, (value, ..))| (handle, value))
    }
}
