use itertools::Itertools as _;

// --- [MODULES] -------------------------------------------------------------------------

mod critical;
mod cycles;
mod editing;
mod invalidation;
mod order;

// --- [FIXTURES] ------------------------------------------------------------------------

fn forward_pairs(count: usize) -> impl Iterator<Item = (usize, usize)> { (0..count).array_combinations().map(<(usize, usize)>::from) }
