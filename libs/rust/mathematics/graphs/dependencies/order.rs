use core::cmp::Reverse;
use core::iter;
use std::collections::HashSet;

use itertools::Itertools as _;
use nonempty_collections::NEVec;
use petgraph::Direction;
use petgraph::acyclic::Acyclic;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use petgraph::visit::{Dfs, EdgeRef as _, NodeFiltered};
use rustworkx_core::dag_algo::{TopologicalSortError, lexicographical_topological_sort};

use super::Order;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn topological<N, E, K>(evaluation: &Acyclic<StableDiGraph<N, E>>, mut key: impl FnMut(NodeIndex) -> K, direction: Direction) -> Result<Vec<NodeIndex>, TopologicalSortError<!>>
where K: Ord {
    lexicographical_topological_sort(evaluation.inner(), |node| Ok::<K, !>(key(node)), direction == Direction::Incoming, None)
}

#[must_use]
pub fn layers<N, E>(evaluation: &Acyclic<StableDiGraph<N, E>>, direction: Direction) -> Vec<NEVec<NodeIndex>> {
    let order = Order::new(evaluation);
    let levels = order
        .pass(direction, |node, levels| evaluation.neighbors_directed(node, direction.opposite()).filter_map(|neighbor| levels[order.ranks[&neighbor]]).max().map_or_default(|level: usize| level + 1));
    evaluation
        .node_indices()
        .filter_map(|node| levels[order.ranks[&node]].map(|level| (level, node)))
        .into_group_map()
        .into_iter()
        .sorted_unstable_by_key(|&(level, _)| level)
        .filter_map(|(_, nodes)| NEVec::try_from_vec(nodes))
        .collect()
}

#[must_use]
pub fn redundant<N, E>(evaluation: &Acyclic<StableDiGraph<N, E>>) -> Vec<EdgeIndex> {
    let order = Order::new(evaluation);
    let position = |node: NodeIndex| order.ranks[&node];
    let graph = evaluation.inner();
    let mut walk = Dfs::from_parts(Vec::new(), HashSet::<NodeIndex>::new());
    let explore = |search: &mut Dfs<_, _>, target, limit| {
        let bounded = NodeFiltered::from_fn(graph, |node| position(node) <= limit);
        search.move_to(target);
        iter::from_fn(|| search.next(&bounded)).for_each(drop);
    };
    let (mut successors, mut redundant) = (Vec::new(), Vec::new());
    order.nodes.iter().copied().for_each(|source| {
        successors.extend(graph.edges(source).map(|edge| (position(edge.target()), Reverse(edge.id()), edge.target())));
        successors.sort_unstable();
        let limit = successors.last().map_or_default(|&(rank, ..)| rank);
        redundant.extend(successors.iter().copied().filter_map(|(rank, Reverse(edge), target)| match rank {
            _ if walk.discovered.contains(&target) => Some(edge),
            last if last == limit => {
                walk.discovered.insert(target);
                None
            }
            _ => {
                explore(&mut walk, target, limit);
                None
            }
        }));
        successors.clear();
        walk.discovered.clear();
    });
    redundant.sort_unstable();
    redundant
}
