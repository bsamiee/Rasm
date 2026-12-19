use itertools::Itertools as _;

fn forward_pairs(count: usize) -> impl Iterator<Item = (usize, usize)> { (0..count).array_combinations().map(<(usize, usize)>::from) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod critical;
mod cycles;
mod editing;
mod invalidation;
mod order;
