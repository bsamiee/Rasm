use core::iter;
use std::alloc::System;

use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use rasm_graphs::dependencies::invalidation::{Outcome, propagate};
use rasm_graphs::dependencies::{DependencyError, evaluation};
use rasm_testing::{CountingAlloc, Reallocation};
use rstest::rstest;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Spread {
    Chain,
    Wave,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

const LAYERS: usize = 5;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
fn invalidation_allocates_linearly_in_the_nodes_it_releases(#[values(Spread::Chain, Spread::Wave)] spread: Spread, #[values(1_000, 100_000)] count: usize) -> Result<(), DependencyError> {
    let (edges, seeds) = match spread {
        Spread::Chain => (
            (0..count / 10)
                .flat_map(|diamond| {
                    let base = diamond * 10;
                    (base + 1..base + 9).flat_map(move |branch| [(base, branch), (branch, base + 9)]).chain((base + 10 < count).then_some((base + 9, base + 10)))
                })
                .collect::<Vec<_>>(),
            1,
        ),
        Spread::Wave => {
            let width = count / LAYERS;
            ((0..count - width).flat_map(|node| [1, 2, 8].map(|offset| (node, (node / width + 1) * width + (node + offset - 1) % width))).collect(), width)
        }
    };
    let network = evaluation(StableDiGraph::<(), ()>::from_edges(edges.into_iter().map(|(source, target)| (NodeIndex::new(source), NodeIndex::new(target)))))?;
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
    assert_eq!(released?, count, "the wave releases every node downstream of its seeds");
    assert!(tally.alloc_count <= 32 + 8 * count && tally.alloc_bytes <= 2048 + 384 * count, "invalidation of {count} nodes allocated {} blocks of {} bytes", tally.alloc_count, tally.alloc_bytes);
    Ok(())
}
