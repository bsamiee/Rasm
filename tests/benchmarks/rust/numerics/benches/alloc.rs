use std::alloc::System;

use rasm_bench::NeverGrowInPlaceAlloc;
use rasm_bench_numerics::allocations;

// --- [COMPOSITION] ---------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc = NeverGrowInPlaceAlloc::new(System);

fn main() { allocations(&ALLOCATOR); }
