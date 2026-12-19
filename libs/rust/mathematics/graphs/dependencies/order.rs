use std::collections::HashSet;

use itertools::Itertools as _;
use nonempty_collections::NEVec;
use petgraph::Direction;
use petgraph::acyclic::Acyclic;
use petgraph::algo::tred::{dag_to_toposorted_adjacency_list, dag_transitive_reduction_closure};
use petgraph::graph::{DefaultIx, IndexType as _};
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoNeighbors as _, NodeIndexable as _};
use rustworkx_core::dag_algo::{TopologicalSortError, lexicographical_topological_sort};

use super::{at, compact, dense, entries, pass};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn topological<N, E, K>(evaluation: &Acyclic<StableDiGraph<N, E>>, mut key: impl FnMut(NodeIndex) -> K, direction: Direction) -> Result<Vec<NodeIndex>, TopologicalSortError<!>>
where K: Ord {
    lexicographical_topological_sort(evaluation.inner(), |node| Ok::<K, !>(key(node)), direction == Direction::Incoming, None)
}

#[must_use]
pub fn layers<N, E>(evaluation: &Acyclic<StableDiGraph<N, E>>, direction: Direction) -> Vec<NEVec<NodeIndex>> {
    let levels = pass(evaluation, direction, |node, levels| {
        evaluation.neighbors_directed(node, direction.opposite()).filter_map(|neighbor| at(levels, neighbor)).max().map_or_default(|level: usize| level + 1)
    });
    entries(&levels).map(|(node, &level)| (level, node)).into_group_map().into_iter().sorted_unstable_by_key(|&(level, _)| level).filter_map(|(_, nodes)| NEVec::try_from_vec(nodes)).collect()
}

#[must_use]
pub fn redundant<N, E>(evaluation: &Acyclic<StableDiGraph<N, E>>) -> Vec<EdgeIndex> {
    let graph = compact(evaluation);
    let mut retained = match graph.node_indices().find(|&node| !graph.neighbors(node).all_equal()) {
        None => graph.edge_references().map(|arc| (arc.source(), arc.target())).collect::<HashSet<_>>(),
        Some(_) => {
            let compacted = dense(evaluation.node_bound(), graph.node_indices().zip(graph.node_weights()).map(|(node, &stable)| (stable, node)));
            let sequence = evaluation.nodes_iter().filter_map(|stable| at(&compacted, stable)).collect::<Vec<_>>();
            let (ordered, _) = dag_to_toposorted_adjacency_list::<_, DefaultIx>(&graph, &sequence);
            let (reduction, _) = dag_transitive_reduction_closure(&ordered);
            sequence
                .iter()
                .enumerate()
                .flat_map(|(rank, &source)| {
                    let sequence = &sequence;
                    reduction.neighbors(DefaultIx::new(rank)).map(move |target| (source, sequence[target.index()]))
                })
                .collect()
        }
    };
    let mut redundant = graph.edge_references().rev().filter_map(|edge| (!retained.remove(&(edge.source(), edge.target()))).then_some(*edge.weight())).collect::<Vec<_>>();
    redundant.reverse();
    redundant
}
