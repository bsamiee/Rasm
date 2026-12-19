use core::cmp;
use std::collections::{BTreeMap, BTreeSet};

use itertools::Itertools as _;
use ordered_float::OrderedFloat;
use petgraph::algo::kosaraju_scc;
use petgraph::graphmap::UnGraphMap;
use petgraph::visit::{EdgeRef as _, IntoNeighborsDirected, Visitable};
use rustworkx_core::connectivity::{articulation_points, connected_components, stoer_wagner_min_cut};
use typed_floats::tf64::PositiveFinite;

use super::Network;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Connectedness {
    Weak,
    Strong,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Biconnected<N, E> {
    pub articulation_points: BTreeSet<N>,
    pub bridges: BTreeSet<E>,
    pub blocks: Vec<BTreeSet<E>>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Cut<N, E> {
    pub value: f64,
    pub side: BTreeSet<N>,
    pub edges: BTreeSet<E>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn components<G>(graph: G, connectedness: Connectedness) -> Vec<BTreeSet<G::NodeId>>
where G: Network + IntoNeighborsDirected + Visitable {
    match connectedness {
        Connectedness::Weak => connected_components(graph).into_iter().map(BTreeSet::from_iter).collect(),
        Connectedness::Strong => kosaraju_scc(graph).into_iter().map(BTreeSet::from_iter).collect(),
    }
}

#[must_use]
pub fn biconnected<G>(graph: G) -> Biconnected<G::NodeId, G::EdgeId>
where G: Network {
    let parallels = graph
        .edge_references()
        .filter(|edge| edge.source() != edge.target())
        .map(|edge| (cmp::minmax(edge.source(), edge.target()), edge.id()))
        .into_group_map()
        .into_iter()
        .collect::<BTreeMap<_, _>>();
    let mut labels = <_>::default();
    let points = articulation_points(&UnGraphMap::<_, ()>::from_edges(parallels.keys().copied().map(<(G::NodeId, G::NodeId)>::from)), Some(&mut labels));
    let blocks = labels
        .into_iter()
        .flat_map(|((source, target), label)| parallels.get(&cmp::minmax(source, target)).into_iter().flatten().map(move |&edge| (label, edge)))
        .into_grouping_map()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .sorted_unstable_by_key(|&(label, _)| label)
        .map(|(_, block)| block)
        .collect::<Vec<_>>();
    Biconnected { articulation_points: points.into_iter().collect(), bridges: blocks.iter().filter(|block| block.len() == 1).flatten().copied().collect(), blocks }
}

#[must_use]
pub fn min_cut<G>(graph: G, weight: impl Fn(G::EdgeRef) -> PositiveFinite) -> Option<Cut<G::NodeId, G::EdgeId>>
where G: Network {
    let mut network = UnGraphMap::<_, _>::new();
    graph.node_identifiers().sorted_unstable().for_each(|node| {
        network.add_node(node);
    });
    let links = graph
        .edge_references()
        .map(|edge| (cmp::minmax(edge.source(), edge.target()), OrderedFloat(weight(edge).get())))
        .filter(|([left, right], _)| left != right)
        .into_grouping_map()
        .sum()
        .into_iter()
        .collect::<BTreeMap<_, _>>();
    links.into_iter().for_each(|([left, right], capacity)| {
        network.add_edge(left, right, capacity);
    });
    let cut = stoer_wagner_min_cut(&network, |edge| Ok::<_, !>(*edge.weight())).into_ok();
    cut.map(|(OrderedFloat(value), side)| {
        let side = side.into_iter().collect::<BTreeSet<_>>();
        let edges = graph.edge_references().filter(|edge| side.contains(&edge.source()) != side.contains(&edge.target())).map(|edge| edge.id()).collect();
        Cut { value, side, edges }
    })
}
