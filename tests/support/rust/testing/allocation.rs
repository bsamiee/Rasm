use core::alloc::{GlobalAlloc, Layout};
use core::mem::DropGuard;
use core::panic::AssertUnwindSafe;
use core::ptr::{self, NonNull};
use core::sync::atomic::{AtomicBool, Ordering};
use std::alloc::System;
use std::collections::VecDeque;

use spin::mutex::SpinMutex;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reallocation {
    InPlace,
    Moving,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Tally {
    pub alloc_count: usize,
    pub alloc_bytes: usize,
    pub realloc_count: usize,
    pub peak_bytes: usize,
    pub live_bytes: usize,
}

#[derive(Debug, Clone, Copy)]
struct Snapshot {
    alloc_count: u128,
    alloc_bytes: u128,
    realloc_count: u128,
    live_bytes: i128,
}

#[derive(Clone, Copy)]
enum Event {
    Allocation { bytes: usize, replaced: Option<usize> },
    Release(usize),
}

#[derive(Debug)]
struct Ledger {
    total: Snapshot,
    windows: VecDeque<(u128, i128), System>,
}

impl Snapshot {
    const ZERO: Self = Self { alloc_count: 0, alloc_bytes: 0, realloc_count: 0, live_bytes: 0 };
}

impl Ledger {
    fn record(&mut self, event: Event) {
        let Self { total, windows } = self;
        windows.back_mut().into_iter().for_each(|(_, peak)| match event {
            Event::Allocation { bytes, replaced } => {
                total.alloc_count = total.alloc_count.saturating_add(1);
                total.alloc_bytes = total.alloc_bytes.saturating_add(bytes.strict_cast());
                total.realloc_count = total.realloc_count.saturating_add(u128::from(replaced.is_some()));
                total.live_bytes += bytes.strict_cast::<i128>() - replaced.unwrap_or_default().strict_cast::<i128>();
                *peak = (*peak).max(total.live_bytes);
            }
            Event::Release(bytes) => total.live_bytes -= bytes.strict_cast::<i128>(),
        });
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct CountingAlloc<A = System> {
    inner: A,
    reallocation: Reallocation,
    active: AtomicBool,
    ledger: AssertUnwindSafe<SpinMutex<Ledger>>,
}

impl<A> CountingAlloc<A> {
    #[must_use]
    pub const fn new(inner: A, reallocation: Reallocation) -> Self {
        Self { inner, reallocation, active: AtomicBool::new(false), ledger: AssertUnwindSafe(SpinMutex::new(Ledger { total: Snapshot::ZERO, windows: VecDeque::new_in(System) })) }
    }

    #[must_use]
    pub fn measure<T>(&self, operation: impl FnOnce() -> T) -> (T, Tally) {
        let (index, start) = {
            let Ledger { total, windows } = &mut *self.ledger.lock();
            let index = match windows.back() {
                Some((index, _)) => *index + 1,
                None => {
                    *total = Snapshot::ZERO;
                    self.active.store(true, Ordering::Release);
                    0
                }
            };
            windows.push_back((index, total.live_bytes));
            (index, *total)
        };
        let window = DropGuard::new(index, |index| {
            _ = self.finish(index);
        });
        let result = operation();
        let (end, peak) = self.finish(DropGuard::dismiss(window));
        (result, Tally {
            alloc_count: end.alloc_count.saturating_sub(start.alloc_count).saturating_cast(),
            alloc_bytes: end.alloc_bytes.saturating_sub(start.alloc_bytes).saturating_cast(),
            realloc_count: end.realloc_count.saturating_sub(start.realloc_count).saturating_cast(),
            peak_bytes: peak.saturating_sub(start.live_bytes).saturating_cast(),
            live_bytes: end.live_bytes.saturating_sub(start.live_bytes).saturating_cast(),
        })
    }

    fn finish(&self, index: u128) -> (Snapshot, i128) {
        let Ledger { total, windows } = &mut *self.ledger.lock();
        let position = windows.partition_point(|(key, _)| *key < index);
        let observed = windows.range(position..).map(|&(_, peak)| peak).fold(total.live_bytes, i128::max);
        _ = windows.remove(position);
        windows.range_mut(..position).next_back().into_iter().for_each(|(_, previous)| *previous = (*previous).max(observed));
        _ = windows.is_empty().then(|| self.active.store(false, Ordering::Release));
        (*total, observed)
    }

    fn record(&self, event: Event) { _ = self.active.load(Ordering::Acquire).then(|| self.ledger.lock().record(event)); }

    fn allocated(&self, block: *mut u8, bytes: usize, replaced: Option<usize>) -> *mut u8 {
        _ = (!block.is_null()).then(|| self.record(Event::Allocation { bytes, replaced }));
        block
    }
}

#[expect(unsafe_code, reason = "GlobalAlloc forwards valid pointers and layouts. Moving realloc copies the shared prefix and frees the old block only after allocation succeeds.")]
unsafe impl<A> GlobalAlloc for CountingAlloc<A>
where A: GlobalAlloc
{
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 { self.allocated(unsafe { self.inner.alloc(layout) }, layout.size(), None) }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 { self.allocated(unsafe { self.inner.alloc_zeroed(layout) }, layout.size(), None) }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        self.record(Event::Release(layout.size()));
        unsafe { self.inner.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        match self.reallocation {
            Reallocation::InPlace => self.allocated(unsafe { self.inner.realloc(ptr, layout, new_size) }, new_size, Some(layout.size())),
            Reallocation::Moving => {
                let resized = unsafe { Layout::from_size_align_unchecked(new_size, layout.align()) };
                let block = self.allocated(unsafe { self.inner.alloc(resized) }, new_size, Some(0));
                NonNull::new(block).into_iter().for_each(|region| unsafe {
                    ptr::copy_nonoverlapping(ptr, region.as_ptr(), layout.size().min(new_size));
                    self.dealloc(ptr, layout);
                });
                block
            }
        }
    }
}
