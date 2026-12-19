use core::borrow::Borrow;
use std::collections::BTreeSet;

use petgraph::Undirected;
use petgraph::algo::min_spanning_tree;
use petgraph::data::Element;
use petgraph::graph::NodeIndex;
use petgraph::visit::{EdgeRef as _, GraphProp};
use rustworkx_core::steiner_tree::{SteinerTreeResult, steiner_tree};
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use super::{Network, NetworkError, compact, indexed, locate};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn tree<G, W>(graph: G, weight: impl Fn(G::EdgeRef) -> W) -> BTreeSet<G::EdgeId>
where
    G: Network,
    W: Ord + Clone,
{
    min_spanning_tree(&compact(graph, &indexed(graph), |edge| (weight(edge), edge.id())))
        .filter_map(|element| match element {
            Element::Edge { weight: (_, edge), .. } => Some(edge),
            Element::Node { .. } => None,
        })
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
    let nodes = indexed(graph);
    let network = compact(graph, &nodes, |edge| (cost(edge), edge.id()));
    let located = terminals.into_iter().map(|node| locate(&nodes, *node.borrow()).map(NodeIndex::new)).collect::<Validated<BTreeSet<_>, _>>().ok().map_err(NetworkError::Refused)?;
    let tree = steiner_tree(&network, &located.into_iter().collect::<Vec<_>>(), |edge| Ok::<f64, !>(edge.weight().0.get())).into_ok();
    Ok(tree.map(|SteinerTreeResult { used_edge_endpoints, .. }| {
        used_edge_endpoints
            .into_iter()
            .filter_map(|(source, target)| network.edges_connecting(NodeIndex::new(source), NodeIndex::new(target)).map(|edge| *edge.weight()).min().map(|(_, edge)| edge))
            .collect()
    }))
}
