use core::cmp::Reverse;
use core::iter;
use std::collections::HashSet;

use itertools::{Either, Itertools as _};
use nonempty_collections::NEVec;
use petgraph::Direction;
use petgraph::acyclic::Acyclic;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use petgraph::visit::{Dfs, EdgeRef as _, NodeFiltered, NodeIndexable as _};
use rustworkx_core::dag_algo::{TopologicalSortError, lexicographical_topological_sort};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn topological<N, E, K>(evaluation: &Acyclic<StableDiGraph<N, E>>, mut key: impl FnMut(NodeIndex) -> K, direction: Direction) -> Result<Vec<NodeIndex>, TopologicalSortError<!>>
where K: Ord {
    lexicographical_topological_sort(evaluation.inner(), |node| Ok::<K, !>(key(node)), direction == Direction::Incoming, None)
}

#[must_use]
pub fn layers<N, E>(evaluation: &Acyclic<StableDiGraph<N, E>>, direction: Direction) -> Vec<NEVec<NodeIndex>> {
    let levels = pass(evaluation, direction, |node, levels| {
        evaluation.neighbors_directed(node, direction.opposite()).filter_map(|neighbor| levels[neighbor.index()]).max().map_or_default(|level: usize| level + 1)
    });
    evaluation
        .node_indices()
        .filter_map(|node| levels[node.index()].map(|level| (level, node)))
        .into_group_map()
        .into_iter()
        .sorted_unstable_by_key(|&(level, _)| level)
        .filter_map(|(_, nodes)| NEVec::try_from_vec(nodes))
        .collect()
}

pub(super) fn pass<N, E, V>(evaluation: &Acyclic<StableDiGraph<N, E>>, direction: Direction, step: impl Fn(NodeIndex, &[Option<V>]) -> V) -> Vec<Option<V>> {
    let nodes = evaluation.nodes_iter();
    let ordered = match direction {
        Direction::Outgoing => Either::Left(nodes),
        Direction::Incoming => Either::Right(nodes.collect::<Vec<_>>().into_iter().rev()),
    };
    let mut values = Vec::from_fn(evaluation.node_bound(), |_| None);
    ordered.for_each(|node| values[node.index()] = Some(step(node, &values)));
    values
}

#[must_use]
pub fn redundant<N, E>(evaluation: &Acyclic<StableDiGraph<N, E>>) -> Vec<EdgeIndex> {
    let position = |node| evaluation.get_position(node);
    let graph = evaluation.inner();
    let mut walk = Dfs::from_parts(Vec::new(), HashSet::<NodeIndex>::new());
    let explore = |search: &mut Dfs<_, _>, target, limit| {
        let bounded = NodeFiltered::from_fn(graph, |node| position(node) <= limit);
        search.move_to(target);
        iter::from_fn(|| search.next(&bounded)).for_each(drop);
    };
    let (mut successors, mut redundant) = (Vec::new(), Vec::new());
    evaluation.nodes_iter().for_each(|source| {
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
