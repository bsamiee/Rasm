use core::alloc::{GlobalAlloc, Layout};
use core::iter;
use core::mem::DropGuard;
use core::panic::AssertUnwindSafe;
use core::ptr::{self, NonNull};
use std::alloc::System;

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

#[derive(Debug)]
struct Ledger {
    total: Tally,
    windows: Vec<Option<Tally>, System>,
}

impl Ledger {
    fn checkpoint(&mut self) -> Tally {
        let Tally { live_bytes, peak_bytes, alloc_count, alloc_bytes, realloc_count } = self.total;
        self.windows.iter_mut().flatten().for_each(|window| {
            window.peak_bytes = window.peak_bytes.max(peak_bytes);
            window.alloc_count = window.alloc_count.saturating_add(alloc_count);
            window.alloc_bytes = window.alloc_bytes.saturating_add(alloc_bytes);
            window.realloc_count = window.realloc_count.saturating_add(realloc_count);
        });
        self.total = Tally { alloc_count: 0, alloc_bytes: 0, realloc_count: 0, peak_bytes: live_bytes, live_bytes };
        self.total
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct CountingAlloc<A = System> {
    inner: A,
    reallocation: Reallocation,
    ledger: AssertUnwindSafe<SpinMutex<Ledger>>,
}

impl<A> CountingAlloc<A> {
    // --- [LIFECYCLE]

    #[must_use]
    pub const fn new(inner: A, reallocation: Reallocation) -> Self {
        Self {
            inner,
            reallocation,
            ledger: AssertUnwindSafe(SpinMutex::new(Ledger { total: Tally { alloc_count: 0, alloc_bytes: 0, realloc_count: 0, peak_bytes: 0, live_bytes: 0 }, windows: Vec::new_in(System) })),
        }
    }

    // --- [MEASUREMENT]

    #[must_use]
    pub fn measure<T>(&self, operation: impl FnOnce() -> T) -> (T, Tally) {
        let mut space = Vec::new_in(System);
        let index = iter::repeat(())
            .find_map(|()| {
                let mut ledger = self.ledger.lock();
                let next = ledger.windows.iter().position(Option::is_none).unwrap_or(ledger.windows.len());
                let required = next + 1;
                match (ledger.windows.len(), ledger.windows.capacity(), space.capacity()) {
                    (len, ..) if next < len => {
                        ledger.windows[next] = Some(ledger.checkpoint());
                        Some(next)
                    }
                    (_, capacity, _) if required <= capacity => {
                        let start = ledger.checkpoint();
                        ledger.windows.push(Some(start));
                        Some(next)
                    }
                    (_, _, capacity) if required <= capacity => {
                        let start = ledger.checkpoint();
                        space.append(&mut ledger.windows);
                        space.push(Some(start));
                        core::mem::swap(&mut space, &mut ledger.windows);
                        Some(next)
                    }
                    _ => {
                        drop(ledger);
                        space.reserve(required);
                        None
                    }
                }
            })
            .unwrap_or_default();
        drop(space);
        let window = DropGuard::new(index, |index| self.ledger.lock().windows[index] = None);
        let result = operation();
        let mut ledger = self.ledger.lock();
        let after = ledger.checkpoint();
        let before = ledger.windows[DropGuard::dismiss(window)].take().unwrap_or(after);
        (result, Tally { peak_bytes: before.peak_bytes - before.live_bytes, live_bytes: after.live_bytes.saturating_sub(before.live_bytes), ..before })
    }

    // --- [ACCOUNTING]

    fn allocated(&self, block: *mut u8, bytes: usize, previous: Option<usize>) -> *mut u8 {
        NonNull::new(block).into_iter().for_each(|_| {
            let released = previous.filter(|_| self.reallocation == Reallocation::InPlace).unwrap_or_default();
            let total = &mut self.ledger.lock().total;
            total.alloc_count = total.alloc_count.saturating_add(1);
            total.alloc_bytes = total.alloc_bytes.saturating_add(bytes);
            total.realloc_count = total.realloc_count.saturating_add(usize::from(previous.is_some()));
            total.live_bytes = total.live_bytes - released + bytes;
            total.peak_bytes = total.peak_bytes.max(total.live_bytes);
        });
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
        self.ledger.lock().total.live_bytes -= layout.size();
        unsafe { self.inner.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        match self.reallocation {
            Reallocation::InPlace => self.allocated(unsafe { self.inner.realloc(ptr, layout, new_size) }, new_size, Some(layout.size())),
            Reallocation::Moving => {
                let resized = unsafe { Layout::from_size_align_unchecked(new_size, layout.align()) };
                let block = self.allocated(unsafe { self.inner.alloc(resized) }, new_size, Some(layout.size()));
                NonNull::new(block).into_iter().for_each(|region| unsafe {
                    ptr::copy_nonoverlapping(ptr, region.as_ptr(), layout.size().min(new_size));
                    self.dealloc(ptr, layout);
                });
                block
            }
        }
    }
}
