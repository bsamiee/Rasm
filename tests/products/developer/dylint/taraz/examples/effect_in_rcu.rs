use core::iter;
use std::sync::{Arc, mpsc};

use arc_swap::{ArcSwap, ArcSwapAny};
use tokio::sync::{Notify, broadcast};

// --- [TYPES] ---------------------------------------------------------------------------

struct State {
    changed: Arc<Notify>,
    count: u32,
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let counter = ArcSwap::from_pointee(0_u32);
    let changed = Arc::new(Notify::new());
    let (writes, _read) = mpsc::channel();
    counter.rcu(|count| {
        let next = **count + 1;
        changed.notify_waiters(); //~ effect_in_rcu
        mpsc::Sender::send(&writes, next) //~ effect_in_rcu
            .map_or_else(|mpsc::SendError(rejected)| Arc::new(rejected.saturating_sub(1)), |()| Arc::new(next))
    });
    changed.notify_waiters();

    //~v qualified_clone
    let state = ArcSwap::from_pointee(State { changed: Arc::clone(&changed), count: 0 });
    ArcSwapAny::rcu(&state, |current| {
        //~v qualified_clone
        let observer = Arc::clone(&current.changed);
        observer.notify_one(); //~ effect_in_rcu
        Arc::new(State { changed: observer, count: current.count + 1 })
    });

    let (events, _observe) = broadcast::channel(4);
    ArcSwap::from_pointee(Some(0_u32)).rcu(|count| {
        Arc::new(count.map(|value| {
            let next = value + 1;
            //~v effect_in_rcu
            events.send(next).map_or_else(|broadcast::error::SendError(rejected)| rejected.saturating_sub(1), |_| next)
        }))
    });
    counter.rcu(|count| {
        Arc::new(Some(**count).map_or_else(
            || 0,
            |value| {
                changed.notify_one(); //~ effect_in_rcu publish after the update succeeds
                value + 1
            },
        ))
    });
    counter.rcu(|count| {
        let publish = || changed.notify_last(); //~ effect_in_rcu publish after the update succeeds
        publish();
        Arc::new(**count + 1)
    });
    counter.rcu(|count| {
        let _publish_later = || changed.notify_last();
        Arc::new(**count + 1)
    });

    let (bounded, _incoming) = tokio::sync::mpsc::channel(4);
    counter.rcu(|count| {
        let (sender, receiver) = mpsc::channel();
        let next = **count + 1;
        drop(bounded.send(next));
        drop(iter::once(next).inspect(|_| changed.notify_one()));
        Arc::new(sender.send(next).map_or_else(|mpsc::SendError(rejected)| rejected.saturating_sub(1), |()| receiver.recv().unwrap_or_else(|mpsc::RecvError| **count)))
    });
}
