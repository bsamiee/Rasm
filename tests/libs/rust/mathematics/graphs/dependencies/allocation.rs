use core::iter;
use std::alloc::System;

use itertools::Itertools as _;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use rasm_graphs::dependencies::invalidation::{Outcome, propagate};
use rasm_graphs::dependencies::{DependencyError, evaluation};
use rasm_testing::{CountingAlloc, Reallocation};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn measure(count: usize, seeds: usize, edges: impl Iterator<Item = (usize, usize)>) -> Result<(), DependencyError> {
    let network = evaluation(StableDiGraph::<(), ()>::from_edges(edges.map(|(source, target)| (NodeIndex::new(source), NodeIndex::new(target)))))?;
    let (released, tally) = ALLOCATOR.measure(|| {
        propagate(&network, (0..seeds).map(NodeIndex::new), None, |mut propagation, mut ready| {
            iter::from_fn(|| {
                let next = ready.pop()?;
                ready.extend(propagation.finish(next, Outcome::Changed));
                Some(())
            })
            .count()
        })
    });
    assert_eq!(released?, count, "expected {seeds} seeds to release every node");
    assert!(tally.alloc_count <= 32 + 8 * count && tally.alloc_bytes <= 2048 + 384 * count, "{count} nodes and {seeds} seeds allocated {} blocks of {} bytes", tally.alloc_count, tally.alloc_bytes);
    Ok(())
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn invalidation_allocates_linearly_in_the_nodes_it_releases() -> Result<(), DependencyError> {
    [1_000, 100_000].into_iter().try_for_each(|count| {
        let chain = (0..count / 10).flat_map(|diamond| {
            let base = diamond * 10;
            (base + 1..base + 9).flat_map(move |branch| [(base, branch), (branch, base + 9)]).chain((base + 10 < count).then_some((base + 9, base + 10)))
        });
        measure(count, 1, chain)?;

        let width = count / 5;
        let wave = (0..count - width).cartesian_product([1, 2, 8]).map(|(node, offset)| (node, (node / width + 1) * width + (node + offset - 1) % width));
        measure(count, width, wave)
    })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);
