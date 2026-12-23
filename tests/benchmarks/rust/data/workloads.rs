use core::iter;

use rasm_bench::Case;

// --- [MODULES] -------------------------------------------------------------------------

mod parquet;
mod readings;

// --- [VALUES] --------------------------------------------------------------------------

const CHUNK: usize = 16_384;
const ROWS: [u32; 2] = [20_000, 2_000_000];
const SEED: u64 = 7;

// --- [FIXTURES] ------------------------------------------------------------------------

fn chunks<T>(mut rows: impl ExactSizeIterator<Item = T>) -> impl Iterator<Item = Vec<T>> {
    let count = rows.len().div_ceil(CHUNK);
    iter::repeat_with(move || rows.by_ref().take(CHUNK).collect()).take(count)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { parquet::cases().chain(readings::cases::<readings::Metered>()).chain(readings::cases::<readings::Profiled>()) }
