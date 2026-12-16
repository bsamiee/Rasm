use core::hint::black_box;

use crate::error::Fault;
use crate::{BenchError, Case, CountingAlloc, report};

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn alloc<A>(allocator: &CountingAlloc<A>, cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    drop(rayon::broadcast(|_| drop(black_box(Box::new(0_u8)))));
    report::sampled(
        |case, held| {
            let tally = allocator.measure(|| {
                held.workload.call();
                held.workload.discard()
            });
            case.allocation.admits(tally).ok_or_else(|| Fault::Allocation { id: case.id, allocation: case.allocation, tally: Box::new(tally) }.into()).map(|()| tally)
        },
        cases,
    )
}
