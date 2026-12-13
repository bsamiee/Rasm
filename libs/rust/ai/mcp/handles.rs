use core::fmt::Display;
use core::mem;
use std::collections::{BTreeMap, VecDeque};
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use futures::FutureExt as _;
use jiff::{SignedDuration, Timestamp};
use tokio::time;
use tokio_util::task::{AbortOnDropHandle, TaskTracker};
use uuid::Uuid;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Handle: From<Uuid> + Copy + Ord + Display + Send + Sync + 'static {
    #[must_use]
    fn mint() -> Self { Uuid::new_v4().into() }
}

impl<K> Handle for K where K: From<Uuid> + Copy + Ord + Display + Send + Sync + 'static {}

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
    live: BTreeMap<K, (V, AbortOnDropHandle<()>)>,
    ended: VecDeque<(K, Ending, Timestamp)>,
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
    K: Handle,
    V: Clone + Send + Sync + 'static,
{
    #[must_use]
    pub fn new(retention: SignedDuration, tracker: TaskTracker) -> Arc<Self> {
        Arc::new(Self { store: Mutex::new(Store { live: BTreeMap::new(), ended: VecDeque::new() }), started: Timestamp::now(), retention, tracker })
    }

    pub fn hold(self: &Arc<Self>, handle: K, value: V) {
        let idle = self.expire(handle);
        drop(self.store.with_mut(|store| store.live.insert(handle, (value, idle))));
    }

    pub fn get(self: &Arc<Self>, handle: K) -> Result<V, HandleError<K>> {
        self.store.with_mut(|store| match store.live.get_mut(&handle) {
            Some((value, idle)) => {
                *idle = self.expire(handle);
                Ok(value.clone())
            }
            None => Err(store.ended.iter().find(|(ended, _, _)| *ended == handle).map_or(HandleError::Unknown { handle, started: self.started }, |&(_, by, at)| HandleError::Ended { handle, by, at })),
        })
    }

    pub fn close(&self, handle: K) -> Option<V> { self.end(handle, Ending::Closed) }

    pub fn list(&self) -> Vec<(K, V)> { self.store.with_mut(|store| store.live.iter().map(|(handle, (value, _))| (*handle, value.clone())).collect()) }

    pub fn drain(&self) -> impl Iterator<Item = (K, V)> { self.store.with_mut(|store| mem::take(&mut store.live)).into_iter().map(|(handle, (value, _))| (handle, value)) }

    fn end(&self, handle: K, by: Ending) -> Option<V> {
        const ENDED: usize = 64;
        self.store.with_mut(|store| {
            let (value, _) = store.live.remove(&handle)?;
            store.ended.push_front((handle, by, Timestamp::now()));
            store.ended.truncate(ENDED);
            Some(value)
        })
    }

    fn expire(self: &Arc<Self>, handle: K) -> AbortOnDropHandle<()> {
        let handles = Arc::downgrade(self);
        let idle = time::sleep(self.retention.unsigned_abs()).map(move |()| drop(handles.upgrade().and_then(|held| held.end(handle, Ending::Idle(held.retention)))));
        AbortOnDropHandle::new(self.tracker.spawn(idle))
    }
}
