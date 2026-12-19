fn forward_pairs(count: usize) -> impl Iterator<Item = (usize, usize)> { (0..count).flat_map(move |source| (source + 1..count).map(move |target| (source, target))) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod critical;
mod cycles;
mod editing;
mod invalidation;
mod order;
