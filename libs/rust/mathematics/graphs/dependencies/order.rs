use core::cell::Cell;
use core::cmp::Reverse;
use std::collections::VecDeque;

use itertools::Itertools as _;
use nonempty_collections::NEVec;
use petgraph::Direction;
use petgraph::acyclic::Acyclic;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use petgraph::visit::{Bfs, EdgeRef as _, NodeFiltered, VisitMap as _, Visitable as _, Walker as _};
use rustworkx_core::dag_algo::{TopologicalSortError, lexicographical_topological_sort};

use super::{at, entries, pass};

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
    let position = |node: NodeIndex| evaluation.get_position(node);
    let graph = evaluation.inner();
    let mut walk = Bfs { stack: VecDeque::new(), discovered: graph.visit_map() };
    let (mut successors, mut reached, mut redundant) = (Vec::new(), Vec::new(), Vec::new());
    evaluation.nodes_iter().for_each(|source| {
        successors.extend(graph.edges(source).map(|edge| (position(edge.target()), Reverse(edge.id()), edge.target())));
        successors.sort_unstable();
        let limit = successors.last().map_or_default(|&(rank, ..)| rank);
        let (earlier, farthest) = successors.split_at(successors.partition_point(|&(rank, ..)| rank < limit));
        let reached_limit = Cell::new(false);
        let bounded = NodeFiltered::from_fn(graph, |node| {
            let rank = position(node);
            (rank == limit).then(|| reached_limit.set(true));
            rank < limit
        });
        redundant.extend(earlier.iter().filter_map(|&(_, Reverse(edge), target)| {
            let fresh = walk.discovered.visit(target);
            walk.stack.extend(fresh.then_some(target));
            reached.extend((&mut walk).iter(&bounded));
            (!fresh).then_some(edge)
        }));
        redundant.extend(farthest.iter().skip(usize::from(!reached_limit.get())).map(|&(_, Reverse(edge), _)| edge));
        reached.iter().for_each(|&node| {
            walk.discovered.unvisit(node);
        });
        successors.clear();
        reached.clear();
    });
    redundant.sort_unstable();
    redundant
}
