use core::fmt::Display;
use core::future::ready;
use core::mem;
use std::collections::{BTreeMap, VecDeque};
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use futures::{StreamExt as _, stream};
use jiff::{SignedDuration, Timestamp};
use tokio::time;
use tokio::time::Instant;
use tokio_util::task::{AbortOnDropHandle, TaskTracker};
use uuid::Uuid;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Handle: From<Uuid> + Copy + Ord + Display + Send + Sync + 'static {
    #[must_use]
    fn mint() -> Self {
        Uuid::new_v4().into()
    }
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
    live: BTreeMap<K, (V, Instant, AbortOnDropHandle<()>)>,
    ended: VecDeque<(K, Ending, Timestamp)>,
}

impl<K: Copy + Ord, V> Store<K, V> {
    fn end(&mut self, handle: K, by: Ending) -> Option<V> {
        const ENDED: usize = 64;
        let (value, _, _) = self.live.remove(&handle)?;
        self.ended.push_front((handle, by, Timestamp::now()));
        self.ended.truncate(ENDED);
        Some(value)
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum HandleError<K> {
    #[error("{handle} ended at {at}, {by}")]
    Ended {
        handle: K,
        by: Ending,
        at: Timestamp,
    },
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
        Arc::new(Self {
            store: Mutex::new(Store {
                live: BTreeMap::new(),
                ended: VecDeque::new(),
            }),
            started: Timestamp::now(),
            retention,
            tracker,
        })
    }

    pub fn hold(self: &Arc<Self>, handle: K, value: V) {
        drop(self.store.with_mut(|entries| {
            let expires = time::sleep(self.retention.unsigned_abs()).deadline();
            let idle = stream::unfold(
                (Arc::downgrade(self), handle, expires),
                async |(handles, key, at)| {
                    time::sleep_until(at).await;
                    let held = handles.upgrade()?;
                    let (renewed, removed) =
                        held.store.with_mut(|store| match store.live.get(&key) {
                            Some((_, deadline, _)) if *deadline > Instant::now() => {
                                (Some(*deadline), None)
                            }
                            Some(_) => (None, store.end(key, Ending::Idle(held.retention))),
                            None => (None, None),
                        });
                    drop(removed);
                    renewed.map(|deadline| ((), (handles, key, deadline)))
                },
            )
            .for_each(ready);
            entries.live.insert(
                handle,
                (
                    value,
                    expires,
                    AbortOnDropHandle::new(self.tracker.spawn(idle)),
                ),
            )
        }));
    }

    pub fn get(&self, handle: K) -> Result<V, HandleError<K>> {
        self.store
            .with_mut(|store| match store.live.get_mut(&handle) {
                Some((value, deadline, _)) => {
                    *deadline = time::sleep(self.retention.unsigned_abs()).deadline();
                    Ok(value.clone())
                }
                None => Err(store
                    .ended
                    .iter()
                    .find(|(ended, _, _)| *ended == handle)
                    .map_or(
                        HandleError::Unknown {
                            handle,
                            started: self.started,
                        },
                        |&(_, by, at)| HandleError::Ended { handle, by, at },
                    )),
            })
    }

    pub fn close(&self, handle: K) -> Option<V> {
        self.store
            .with_mut(|store| store.end(handle, Ending::Closed))
    }

    pub fn list(&self) -> Vec<(K, V)> {
        self.store.with_mut(|store| {
            store
                .live
                .iter()
                .map(|(handle, (value, ..))| (*handle, value.clone()))
                .collect()
        })
    }

    pub fn drain(&self) -> impl Iterator<Item = (K, V)> {
        self.store
            .with_mut(|store| mem::take(&mut store.live))
            .into_iter()
            .map(|(handle, (value, ..))| (handle, value))
    }
}
