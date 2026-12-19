use core::borrow::Borrow;
use core::cmp;
use std::collections::BTreeSet;

use itertools::Itertools as _;
use petgraph::Undirected;
use petgraph::graphmap::UnGraphMap;
use petgraph::unionfind::UnionFind;
use petgraph::visit::{EdgeRef as _, GraphProp, NodeIndexable as _};
use rustworkx_core::steiner_tree::{SteinerTreeResult, steiner_tree};
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use super::{Network, NetworkError, Topology};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn tree<G, W>(graph: G, weight: impl Fn(G::EdgeRef) -> W) -> BTreeSet<G::EdgeId>
where
    G: Network,
    W: Ord,
{
    let topology = Topology::new(graph);
    let mut forest = UnionFind::new(topology.nodes.len());
    topology
        .arcs()
        .map(|(source, target, edge)| (weight(edge), edge.id(), source, target))
        .sorted_unstable()
        .filter_map(|(_, edge, source, target)| forest.union(source, target).then_some(edge))
        .collect()
}

pub fn steiner<G>(
    graph: G,
    terminals: impl IntoIterator<Item: Borrow<G::NodeId>>,
    cost: impl Fn(G::EdgeRef) -> PositiveFinite,
) -> Result<Option<BTreeSet<G::EdgeId>>, NetworkError<G::NodeId, G::EdgeId>>
where
    G: Network + GraphProp<EdgeType = Undirected>,
    G::NodeId: Send + Sync,
    G::EdgeId: Send + Sync,
{
    let topology = Topology::new(graph);
    let located = terminals.into_iter().map(|node| topology.locate(*node.borrow()).map(|index| topology.nodes[index])).collect::<Validated<BTreeSet<_>, _>>().ok().map_err(NetworkError::Refused)?;
    let mut network = UnGraphMap::<_, _>::new();
    topology.nodes.into_iter().for_each(|node| {
        network.add_node(node);
    });
    graph.edge_references().map(|edge| (cmp::minmax(edge.source(), edge.target()), (cost(edge), edge.id()))).into_grouping_map().min().into_iter().sorted_unstable_by_key(|&(ends, _)| ends).for_each(
        |([source, target], edge)| {
            network.add_edge(source, target, edge);
        },
    );
    let tree = steiner_tree(&network, &located.into_iter().collect::<Vec<_>>(), |edge| Ok::<f64, !>(edge.weight().0.get())).into_ok();
    Ok(tree.map(|SteinerTreeResult { used_edge_endpoints, .. }| used_edge_endpoints.into_iter().map(|(source, target)| network[(network.from_index(source), network.from_index(target))].1).collect()))
}
