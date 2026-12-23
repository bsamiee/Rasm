use core::iter;
use std::alloc::System;

use itertools::{Either, Itertools as _};
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use rasm_graphs::dependencies::invalidation::{Outcome, Propagation, Ready, propagate};
use rasm_graphs::dependencies::{DependencyError, evaluation};
use rasm_testing::{CountingAlloc, Reallocation};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn release<'id>(mut propagation: Propagation<'_, 'id, (), ()>, mut ready: Vec<Ready<'id>>) -> usize {
    iter::from_fn(|| {
        let next = ready.pop()?;
        let node = next.node;
        ready.extend(propagation.finish(next, Outcome::Changed));
        Some(node)
    })
    .count()
}

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Spread {
    Chain,
    Wave,
}

impl Spread {
    fn edges(self, count: usize) -> (impl Iterator<Item = (usize, usize)>, usize) {
        match self {
            Self::Chain => (
                Either::Left((0..count / 10).flat_map(move |diamond| {
                    let base = diamond * 10;
                    (base + 1..base + 9).flat_map(move |branch| [(base, branch), (branch, base + 9)]).chain((base + 10 < count).then_some((base + 9, base + 10)))
                })),
                1,
            ),
            Self::Wave => {
                let width = count / 5;
                (Either::Right((0..count - width).cartesian_product([1, 2, 8]).map(move |(node, offset)| (node, (node / width + 1) * width + (node + offset - 1) % width))), width)
            }
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn invalidation_allocates_linearly_in_the_nodes_it_releases() -> Result<(), DependencyError> {
    [Spread::Chain, Spread::Wave].into_iter().cartesian_product([1_000, 100_000]).try_for_each(|(spread, count)| {
        let (edges, seeds) = spread.edges(count);
        let network = evaluation(StableDiGraph::<(), ()>::from_edges(edges.map(|(source, target)| (NodeIndex::new(source), NodeIndex::new(target)))))?;
        let (released, tally) = ALLOCATOR.measure(|| propagate(&network, (0..seeds).map(NodeIndex::new), None, release));
        assert_eq!(released?, count, "{spread:?} releases every node downstream of its seeds");
        assert!(tally.alloc_count <= 32 + 8 * count && tally.alloc_bytes <= 2048 + 384 * count, "{spread:?} of {count} nodes allocated {} blocks of {} bytes", tally.alloc_count, tally.alloc_bytes);
        Ok(())
    })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);
