use core::cmp::Reverse;
use core::iter;
use std::collections::HashSet;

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
    let count = levels.iter().flatten().max().map_or_default(|level| level + 1);
    let mut layers = Vec::from_fn(count, |_| Vec::new());
    levels.into_iter().enumerate().filter_map(|(index, level)| Some((level?, NodeIndex::new(index)))).for_each(|(level, node)| layers[level].push(node));
    layers.into_iter().filter_map(NEVec::try_from_vec).collect()
}

pub(super) fn pass<N, E, V>(evaluation: &Acyclic<StableDiGraph<N, E>>, direction: Direction, step: impl Fn(NodeIndex, &[Option<V>]) -> V) -> Vec<Option<V>> {
    let mut values = Vec::from_fn(evaluation.node_bound(), |_| None);
    let visit = |node: NodeIndex| values[node.index()] = Some(step(node, &values));
    match direction {
        Direction::Outgoing => evaluation.nodes_iter().for_each(visit),
        Direction::Incoming => evaluation.nodes_iter().collect::<Vec<_>>().into_iter().rev().for_each(visit),
    }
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
