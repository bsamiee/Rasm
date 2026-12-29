#![feature(iter_order_by, macro_derive)]

use rasm_bench::Case;

// --- [MODULES] -------------------------------------------------------------------------

mod parquet;
mod readings;

// --- [VALUES] --------------------------------------------------------------------------

const CHUNK: usize = 16_384;
const ROWS: [u32; 2] = [20_000, 2_000_000];
const SEED: u64 = 7;

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn cases() -> impl Iterator<Item = Case> { parquet::cases().chain(readings::cases::<readings::Metered>()).chain(readings::cases::<readings::Profiled>()) }
