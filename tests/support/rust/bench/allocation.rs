use core::alloc::{GlobalAlloc, Layout};
use core::ptr;
use core::sync::atomic::AtomicUsize;
use core::sync::atomic::Ordering::Relaxed;
use std::alloc::System;
use std::thread;

use serde::Serialize;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reallocation {
    InPlace,
    Moving,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHARDS: usize = 64;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct Tally {
    pub alloc_count: usize,
    pub alloc_bytes: usize,
    pub realloc_count: usize,
    pub peak_bytes: usize,
    #[serde(rename = "curr_bytes")]
    pub live_bytes: usize,
}

#[derive(Debug)]
#[repr(align(128))]
struct Shard {
    alloc_count: AtomicUsize,
    alloc_bytes: AtomicUsize,
    realloc_count: AtomicUsize,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct CountingAlloc<A = System> {
    inner: A,
    reallocation: Reallocation,
    shards: [Shard; SHARDS],
    live: AtomicUsize,
    peak: AtomicUsize,
}

impl<A> CountingAlloc<A> {
    // --- [LIFECYCLE]

    #[must_use]
    pub const fn new(inner: A, reallocation: Reallocation) -> Self {
        Self {
            inner,
            reallocation,
            shards: [const { Shard { alloc_count: AtomicUsize::new(0), alloc_bytes: AtomicUsize::new(0), realloc_count: AtomicUsize::new(0) } }; SHARDS],
            live: AtomicUsize::new(0),
            peak: AtomicUsize::new(0),
        }
    }

    // --- [MEASUREMENT]

    pub(crate) fn measure(&self, operation: impl FnOnce()) -> Tally {
        let before = self.tally();
        self.peak.store(before.live_bytes, Relaxed);
        operation();
        let after = self.tally();
        Tally {
            alloc_count: after.alloc_count.saturating_sub(before.alloc_count),
            alloc_bytes: after.alloc_bytes.saturating_sub(before.alloc_bytes),
            realloc_count: after.realloc_count.saturating_sub(before.realloc_count),
            peak_bytes: after.peak_bytes.saturating_sub(before.live_bytes),
            live_bytes: after.live_bytes.saturating_sub(before.live_bytes),
        }
    }

    fn tally(&self) -> Tally {
        let total = |count: fn(&Shard) -> &AtomicUsize| self.shards.iter().map(|shard| count(shard).load(Relaxed)).sum::<usize>();
        Tally {
            alloc_count: total(|shard| &shard.alloc_count),
            alloc_bytes: total(|shard| &shard.alloc_bytes),
            realloc_count: total(|shard| &shard.realloc_count),
            peak_bytes: self.peak.load(Relaxed),
            live_bytes: self.live.load(Relaxed),
        }
    }

    // --- [ACCOUNTING]

    fn shard(&self) -> &Shard { &self.shards[(thread::current_id().as_u64().get() % SHARDS.strict_cast::<u64>()).strict_cast::<usize>()] }

    fn allocated(&self, block: *mut u8, bytes: usize, previous: Option<usize>) -> *mut u8 {
        match block.is_null() {
            true => block,
            false => {
                let shard = self.shard();
                shard.alloc_count.fetch_add(1, Relaxed);
                shard.alloc_bytes.fetch_add(bytes, Relaxed);
                previous.into_iter().for_each(|_| {
                    shard.realloc_count.fetch_add(1, Relaxed);
                });
                let old = previous.unwrap_or(0);
                match bytes.checked_sub(old) {
                    Some(growth) => self.grew(growth),
                    None => self.shrank(old - bytes),
                }
                block
            }
        }
    }

    fn grew(&self, bytes: usize) { self.peak.fetch_max(self.live.fetch_add(bytes, Relaxed) + bytes, Relaxed); }

    fn shrank(&self, bytes: usize) { self.live.fetch_sub(bytes, Relaxed); }
}

#[expect(unsafe_code, reason = "GlobalAlloc forwards valid pointers and layouts. Moving realloc copies the shared prefix and frees the old block only after allocation succeeds.")]
unsafe impl<A> GlobalAlloc for CountingAlloc<A>
where A: GlobalAlloc
{
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 { self.allocated(unsafe { self.inner.alloc(layout) }, layout.size(), None) }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 { self.allocated(unsafe { self.inner.alloc_zeroed(layout) }, layout.size(), None) }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        self.shrank(layout.size());
        unsafe { self.inner.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        match self.reallocation {
            Reallocation::InPlace => self.allocated(unsafe { self.inner.realloc(ptr, layout, new_size) }, new_size, Some(layout.size())),
            Reallocation::Moving => {
                let block = unsafe { self.alloc(Layout::from_size_align_unchecked(new_size, layout.align())) };
                match block.is_null() {
                    true => block,
                    false => {
                        unsafe {
                            ptr::copy_nonoverlapping(ptr, block, layout.size().min(new_size));
                            self.dealloc(ptr, layout)
                        };
                        self.shard().realloc_count.fetch_add(1, Relaxed);
                        block
                    }
                }
            }
        }
    }
}
