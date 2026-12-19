use core::iter;

use rasm_bench::Case;

mod parquet;
mod readings;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROWS: [u32; 2] = [20_000, 2_000_000];
const CHUNK: usize = 16_384;
const SEED: u64 = 7;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn chunks<T>(mut rows: impl ExactSizeIterator<Item = T>) -> impl Iterator<Item = Vec<T>> {
    let count = rows.len().div_ceil(CHUNK);
    iter::repeat_with(move || rows.by_ref().take(CHUNK).collect()).take(count)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { parquet::cases().chain(readings::cases::<readings::Metered>()).chain(readings::cases::<readings::Profiled>()) }
