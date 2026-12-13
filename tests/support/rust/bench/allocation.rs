use core::alloc::{GlobalAlloc, Layout};
use core::ptr;
use core::sync::atomic::Ordering::{Acquire, Relaxed, Release};
use core::sync::atomic::{AtomicBool, AtomicUsize};
use std::alloc::System;
use std::thread::AccessError;

use crate::{AllocationDrift, BenchError};

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHARD_COUNT: usize = 64;

thread_local! {
    static SHARD: u8 = const { 0 };
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reallocation {
    InPlace,
    Moving,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct AllocationStats {
    pub allocs: usize,
    pub deallocs: usize,
    pub reallocs: usize,
    pub bytes_allocated: usize,
    pub peak_live_bytes: usize,
    pub live_bytes: usize,
}

impl AllocationStats {
    pub fn require_zero_alloc(&self) -> Result<(), BenchError> {
        (self.allocs == 0 && self.reallocs == 0 && self.bytes_allocated == 0).then_some(()).ok_or(BenchError::SteadyStateAllocation {
            allocs: self.allocs,
            bytes: self.bytes_allocated,
            reallocs: self.reallocs,
        })
    }

    pub fn require_no_retained(&self) -> Result<(), BenchError> { (self.live_bytes == 0).then_some(()).ok_or(BenchError::AllocationDrift { kind: AllocationDrift::Retained, bytes: self.live_bytes }) }
}

#[derive(Debug)]
#[repr(align(64))]
struct Shard {
    allocs: AtomicUsize,
    deallocs: AtomicUsize,
    reallocs: AtomicUsize,
    bytes: AtomicUsize,
}

impl Shard {
    const fn new() -> Self { Self { allocs: AtomicUsize::new(0), deallocs: AtomicUsize::new(0), reallocs: AtomicUsize::new(0), bytes: AtomicUsize::new(0) } }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct CountingAlloc<A = System> {
    inner: A,
    reallocation: Reallocation,
    shards: [Shard; SHARD_COUNT],
    active: AtomicBool,
    live: AtomicUsize,
    peak: AtomicUsize,
}

impl<A> CountingAlloc<A> {
    // --- [LIFECYCLE]

    #[must_use]
    pub const fn new(inner: A, reallocation: Reallocation) -> Self { Self { inner, reallocation, shards: [const { Shard::new() }; SHARD_COUNT], active: AtomicBool::new(false), live: AtomicUsize::new(0), peak: AtomicUsize::new(0) } }

    pub fn measure<T>(&self, operation: impl FnOnce() -> T) -> Result<(T, AllocationStats), BenchError> {
        let _scope = AllocationScope::begin(&self.active)?;
        let before = self.snapshot();
        self.peak.store(before.live_bytes, Relaxed);
        let result = operation();
        let after = self.snapshot();
        let live_bytes = after
            .live_bytes
            .checked_sub(before.live_bytes)
            .ok_or_else(|| BenchError::AllocationDrift { kind: AllocationDrift::BaselineReleased, bytes: before.live_bytes.abs_diff(after.live_bytes) })?;
        Ok((
            result,
            AllocationStats {
                allocs: after.allocs.saturating_sub(before.allocs),
                deallocs: after.deallocs.saturating_sub(before.deallocs),
                reallocs: after.reallocs.saturating_sub(before.reallocs),
                bytes_allocated: after.bytes_allocated.saturating_sub(before.bytes_allocated),
                peak_live_bytes: after.peak_live_bytes.saturating_sub(before.live_bytes),
                live_bytes,
            },
        ))
    }

    // --- [ACCOUNTING]

    fn shard(&self) -> &Shard {
        match SHARD.try_with(|slot| (ptr::from_ref(slot).addr() >> 6) % SHARD_COUNT) {
            Ok(index) => &self.shards[index],
            Err(AccessError { .. }) => &self.shards[0],
        }
    }

    fn snapshot(&self) -> AllocationStats {
        self.shards.iter().fold(AllocationStats { peak_live_bytes: self.peak.load(Relaxed), live_bytes: self.live.load(Relaxed), ..AllocationStats::default() }, |held, shard| AllocationStats {
            allocs: held.allocs.saturating_add(shard.allocs.load(Relaxed)),
            deallocs: held.deallocs.saturating_add(shard.deallocs.load(Relaxed)),
            reallocs: held.reallocs.saturating_add(shard.reallocs.load(Relaxed)),
            bytes_allocated: held.bytes_allocated.saturating_add(shard.bytes.load(Relaxed)),
            ..held
        })
    }

    fn allocated(&self, bytes: usize) {
        let shard = self.shard();
        shard.allocs.fetch_add(1, Relaxed);
        shard.bytes.fetch_add(bytes, Relaxed);
        self.peak.fetch_max(self.live.fetch_add(bytes, Relaxed) + bytes, Relaxed);
    }

    fn deallocated(&self, bytes: usize) {
        self.shard().deallocs.fetch_add(1, Relaxed);
        self.live.fetch_sub(bytes, Relaxed);
    }

    fn reallocated(&self, old: usize, new: usize) {
        let shard = self.shard();
        shard.reallocs.fetch_add(1, Relaxed);
        shard.allocs.fetch_add(1, Relaxed);
        shard.deallocs.fetch_add(1, Relaxed);
        shard.bytes.fetch_add(new, Relaxed);
        match new.checked_sub(old) {
            Some(growth) => {
                self.peak.fetch_max(self.live.fetch_add(growth, Relaxed) + growth, Relaxed);
            }
            None => {
                self.live.fetch_sub(old - new, Relaxed);
            }
        }
    }
}

#[expect(unsafe_code, reason = "GlobalAlloc forwards valid layouts and pointers; moving realloc allocates before copying the size shared by both layouts and releasing the original")]
unsafe impl<A> GlobalAlloc for CountingAlloc<A>
where A: GlobalAlloc
{
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let ptr = unsafe { self.inner.alloc(layout) };
        if !ptr.is_null() {
            self.allocated(layout.size());
        }
        ptr
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        let ptr = unsafe { self.inner.alloc_zeroed(layout) };
        if !ptr.is_null() {
            self.allocated(layout.size());
        }
        ptr
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        self.deallocated(layout.size());
        unsafe { self.inner.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        match self.reallocation {
            Reallocation::Moving => {
                let new_layout = unsafe { Layout::from_size_align_unchecked(new_size, layout.align()) };
                let next = unsafe { self.alloc(new_layout) };
                if !next.is_null() {
                    let copied = layout.size().min(new_size);
                    unsafe { ptr::copy_nonoverlapping(ptr, next, copied) };
                    unsafe { self.dealloc(ptr, layout) };
                    self.shard().reallocs.fetch_add(1, Relaxed);
                }
                next
            }
            Reallocation::InPlace => {
                let next = unsafe { self.inner.realloc(ptr, layout, new_size) };
                if !next.is_null() {
                    self.reallocated(layout.size(), new_size);
                }
                next
            }
        }
    }
}

#[derive(Debug)]
pub(crate) struct AllocationScope<'scope>(&'scope AtomicBool);

impl<'scope> AllocationScope<'scope> {
    pub(crate) fn begin(active: &'scope AtomicBool) -> Result<Self, BenchError> {
        active.compare_exchange(false, true, Acquire, Relaxed).map(|_| Self(active)).map_err(|_| BenchError::AllocationScopeActive)
    }
}

impl Drop for AllocationScope<'_> {
    fn drop(&mut self) { self.0.store(false, Release); }
}
