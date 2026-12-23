#![cfg_attr(dylint_lib = "taraz", allow(let_discard, single_impl_trait, statement_control_flow, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::cell::Cell;
use core::hint::black_box;
use std::collections::VecDeque;

// --- [MODULES] -------------------------------------------------------------------------

mod shadowed_option {
    use super::VecDeque;

    // --- [TYPES] -----------------------------------------------------------------------

    trait Presence {
        fn is_some(self) -> bool;
    }

    impl<T> Presence for Option<T> {
        fn is_some(self) -> bool { false }
    }

    // --- [OPERATIONS] ------------------------------------------------------------------

    pub(super) fn trim(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
        while recent.len() > kept && recent.pop_front().is_some() {}
        recent
    }
}

// --- [TYPES] ---------------------------------------------------------------------------

trait Measured {
    fn len(&self) -> usize;
}

trait Retained {
    fn retain_back(&mut self, kept: usize);
}

impl Measured for VecDeque<u32> {
    fn len(&self) -> usize { 0 }
}

impl Retained for &mut VecDeque<u32> {
    fn retain_back(&mut self, _: usize) { self.clear(); }
}

struct History {
    entries: VecDeque<u32>,
    limit: usize,
}

impl History {
    fn trim(&mut self) {
        //~v manual_retain_back
        while self.entries.len() > self.limit {
            self.entries.pop_front();
        }
    }
}

struct Limits {
    values: Vec<usize>,
    queries: Cell<usize>,
}

impl AsRef<Limits> for Limits {
    fn as_ref(&self) -> &Self {
        self.queries.update(|queries| queries.saturating_add(1));
        self
    }
}

struct Observed(u32);

impl Drop for Observed {
    fn drop(&mut self) {
        if self.0 == 0 {
            std::panic::panic_any(self.0);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONDITIONAL_LOOPS]

fn assigned(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    //~v manual_retain_back
    while recent.len() > kept {
        _ = recent.pop_front();
    }
    recent
}

fn bounded(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    //~v manual_retain_back
    while recent.len() > kept {
        let _ = recent.pop_front();
    }
    recent
}

fn dropped(mut recent: VecDeque<String>, kept: usize) -> VecDeque<String> {
    //~v manual_retain_back
    while recent.len() > kept {
        drop(recent.pop_front());
    }
    recent
}

macro_rules! trimmed {
    ($recent:expr, $kept:expr) => {
        //~v manual_retain_back
        while $recent.len() > $kept {
            $recent.pop_front();
        }
    };
}

fn expanded(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    trimmed!(recent, kept);
    recent
}

fn guarded(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    //~v manual_retain_back
    loop {
        if recent.len() <= kept {
            break;
        }
        recent.pop_front();
    }
    recent
}

fn matched(mut recent: VecDeque<u32>, kept: Option<usize>) -> VecDeque<u32> {
    match kept {
        Some(kept) =>
            while recent.len() > kept {
                recent.pop_front();
            },
        None => {}
    }
    recent
}

fn nested(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    //~v manual_retain_back
    while recent.len() > kept {
        {
            {
                let _ = recent.pop_front();
            };
        };
    }
    recent
}

fn qualified(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    //~v manual_retain_back
    while VecDeque::len(&recent) > kept {
        VecDeque::pop_front(&mut recent);
    }
    recent
}

fn reversed(mut recent: VecDeque<u32>) -> VecDeque<u32> {
    //~v manual_retain_back
    while 3 < recent.len() {
        recent.pop_front();
    }
    recent
}

fn tested(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    while recent.len() > kept && recent.pop_front().is_some() {} //~ manual_retain_back
    recent
}

// --- [RANGES]

fn counted(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    //~v manual_retain_back
    for _ in 0..recent.len().saturating_sub(kept) {
        recent.pop_front();
    }
    recent
}

fn drained(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    recent.drain(..recent.len().saturating_sub(kept)); //~ manual_retain_back
    recent
}

fn drained_self(mut recent: VecDeque<u32>) -> VecDeque<u32> {
    recent.drain(..recent.len().saturating_sub(recent.len()));
    recent
}

fn ranged(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    //~v manual_retain_back
    for _ in kept..recent.len() {
        recent.pop_front();
    }
    recent
}

fn ranged_self(mut recent: VecDeque<u32>) -> VecDeque<u32> {
    for _ in recent.len()..recent.len() {
        recent.pop_front();
    }
    recent
}

fn subtracted(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    recent.drain(..recent.len() - kept);
    recent
}

// --- [OBSERVABLE_EFFECTS]

fn collected(mut recent: VecDeque<u32>, kept: usize) -> Vec<u32> { recent.drain(..recent.len().saturating_sub(kept)).collect() }

fn counted_other(mut recent: VecDeque<u32>, kept: usize) -> u32 {
    let mut total = 0;
    while recent.len() > kept {
        total += recent.pop_front().unwrap_or_default();
    }
    total
}

fn delegated(mut recent: VecDeque<u32>, limits: &Limits) -> VecDeque<u32> {
    while recent.len() > <&Limits as AsRef<Limits>>::as_ref(&limits).values.len() {
        recent.pop_front();
    }
    recent
}

fn indexed(mut recent: VecDeque<u32>, kept: &[usize], index: fn() -> usize) -> VecDeque<u32> {
    while VecDeque::len(&recent) > kept[index()] {
        VecDeque::pop_front(&mut recent);
    }
    recent
}

fn observed(mut recent: VecDeque<Observed>, kept: usize) -> VecDeque<Observed> {
    while recent.len() > kept {
        recent.pop_front();
    }
    recent
}

fn shrinking(mut recent: VecDeque<u32>) -> VecDeque<u32> {
    while recent.len() > recent.len() / 2 {
        recent.pop_front();
    }
    recent
}

// --- [COLLECTION_METHODS]

fn back(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    while recent.len() > kept {
        recent.pop_back();
    }
    recent
}

fn listed(mut recent: Vec<u32>, kept: usize) -> Vec<u32> {
    while recent.len() > kept {
        recent.remove(0);
    }
    recent
}

fn overridden(mut recent: VecDeque<u32>, kept: usize) -> VecDeque<u32> {
    while <VecDeque<u32> as Measured>::len(&recent) > kept {
        recent.pop_front();
    }
    recent
}

fn shadowed(mut recent: &mut VecDeque<u32>, kept: usize) {
    //~v manual_retain_back
    while recent.len() > kept {
        recent.pop_front();
    }
    Retained::retain_back(&mut recent, kept);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let mut history = History { entries: VecDeque::from([1, 2, 3]), limit: 2 };
    history.trim();
    let recent = VecDeque::from([1, 2, 3, 4]);

    black_box(nested(recent.clone(), 2));
    black_box(indexed(recent.clone(), &[2], || 0));
    black_box(qualified(recent.clone(), 2));
    black_box(observed(VecDeque::from([Observed(1)]), 0));
    black_box(shrinking(recent.clone()));
    let limits = Limits { values: vec![1, 2], queries: Cell::new(0) };
    black_box((delegated(recent.clone(), &limits), limits.queries.get()));
    black_box(overridden(recent.clone(), 2));
    let mut borrowed = recent.clone();
    shadowed(&mut borrowed, 2);
    black_box(borrowed);

    black_box((ranged_self(recent.clone()), drained_self(recent.clone())));
    black_box(&(history.entries, bounded(recent.clone(), 2), reversed(recent.clone()), drained(recent.clone(), 2), collected(recent.clone(), 2), listed(vec![1, 2, 3], 1)));
    black_box(&(
        dropped(VecDeque::from([String::from("a")]), 2),
        assigned(recent.clone(), 2),
        guarded(recent.clone(), 2),
        counted(recent.clone(), 2),
        ranged(recent.clone(), 2),
        tested(recent.clone(), 2),
    ));
    black_box(shadowed_option::trim(recent.clone(), 2));
    black_box(&(subtracted(recent.clone(), 2), expanded(recent.clone(), 2), counted_other(recent.clone(), 2), matched(recent.clone(), Some(2)), back(recent, 2)));
}
