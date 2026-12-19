use core::borrow::Borrow;
use core::{cmp, iter};
use std::collections::{BTreeMap, BTreeSet};

use itertools::Itertools as _;
use petgraph::algo::{PositiveMeasure, dinics};
use petgraph::data::{Element, FromElements as _};
use petgraph::graph::{Graph, NodeIndex};
use petgraph::graphmap::UnGraphMap;
use petgraph::visit::{Bfs, EdgeFiltered, EdgeRef as _, GraphProp, NodeIndexable as _, UndirectedAdaptor, VisitMap as _, Walker as _};
use petgraph::{Directed, Undirected};
use rustworkx_core::max_weight_matching::max_weight_matching;
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use super::connectivity::Cut;
use super::{Network, NetworkError, Refusal, Topology};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Cardinality {
    Any,
    Maximum,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Flow<N, E> {
    pub cut: Cut<N, E>,
    pub flows: BTreeMap<E, f64>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, PartialOrd, derive_more::Add, derive_more::Sub)]
struct Capacity(f128);

impl PositiveMeasure for Capacity {
    fn zero() -> Self { Self(0.0) }
    fn max() -> Self { Self(f128::MAX) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn maximum<G>(
    graph: G,
    sources: impl IntoIterator<Item: Borrow<G::NodeId>>,
    sinks: impl IntoIterator<Item: Borrow<G::NodeId>>,
    capacity: impl Fn(G::EdgeRef) -> PositiveFinite,
) -> Result<Flow<G::NodeId, G::EdgeId>, NetworkError<G::NodeId, G::EdgeId>>
where
    G: Network,
{
    let topology = Topology::new(graph);
    let nodes = &topology.nodes;
    let undirected = !graph.is_directed();
    let supply = sources.into_iter().map(|node| *node.borrow()).collect::<BTreeSet<_>>();
    let demand = sinks.into_iter().map(|node| *node.borrow()).collect::<BTreeSet<_>>();
    let located = |terminals: &BTreeSet<G::NodeId>| terminals.iter().map(|&node| topology.locate(node)).collect::<Validated<Vec<_>, _>>();
    let coincident = supply.intersection(&demand).map(|&node| Validated::<(), _>::fail(Refusal::Coincident(node))).collect::<Validated<(), _>>();
    let (from, to) = located(&supply).map3(located(&demand), coincident, |from, to, ()| (from, to)).ok().map_err(NetworkError::Refused)?;
    let [origin, terminus] = [0, 1].map(|offset| NodeIndex::new(nodes.len() + offset));
    let mut identities = Vec::new();
    let mut network = Graph::<(), Capacity, Directed>::from_elements(iter::repeat_n(Element::Node { weight: () }, nodes.len() + 2).chain(topology.arcs().map(|(source, target, edge)| {
        identities.push(edge.id());
        Element::Edge { source, target, weight: Capacity(f128::from(capacity(edge).get())) }
    })));
    (0..identities.len()).take_while(|_| undirected).for_each(|index| {
        let arc = &network.raw_edges()[index];
        network.add_edge(arc.target(), arc.source(), arc.weight);
    });
    from.into_iter().map(|source| (origin, NodeIndex::new(source))).chain(to.into_iter().map(|sink| (NodeIndex::new(sink), terminus))).for_each(|(source, target)| {
        network.add_edge(source, target, Capacity(f128::INFINITY));
    });
    let (_, flows) = dinics(&network, origin, terminus);
    let residual = EdgeFiltered::from_fn(UndirectedAdaptor(&network), |arc| {
        let index = arc.id().index();
        let flow = flows[index];
        match network.raw_edges()[index].source() {
            source if source == arc.source() => flow < *arc.weight(),
            _ => flow > Capacity::zero(),
        }
    });
    let mut reached = Bfs::new(&residual, origin);
    let side = (&mut reached).iter(&residual).filter_map(|node| nodes.get_index(node.index()).copied()).collect();
    let inside = |node| reached.discovered.is_visited(&node);
    let mut edges = BTreeSet::new();
    let value = iter::zip(network.raw_edges(), &identities)
        .filter(|(arc, _)| {
            let tail = inside(arc.source());
            tail != inside(arc.target()) && (tail || undirected)
        })
        .map(|(arc, &id)| {
            edges.insert(id);
            arc.weight.0
        })
        .fold(0.0, core::ops::Add::add);
    let backward = undirected.then(|| &flows[identities.len()..]);
    let flows = identities
        .into_iter()
        .enumerate()
        .filter_map(|(index, id)| {
            let net = (flows[index].0 - backward.map_or(0.0, |backward| backward[index].0)).cast::<f64>();
            (net != 0.0).then_some((id, net))
        })
        .collect();
    Ok(Flow { cut: Cut { value: value.cast::<f64>(), side, edges }, flows })
}

pub fn matching<G>(graph: G, weight: impl Fn(G::EdgeRef) -> i128, cardinality: Cardinality) -> Result<BTreeSet<G::EdgeId>, NetworkError<G::NodeId, G::EdgeId>>
where G: Network + GraphProp<EdgeType = Undirected> {
    let relevant = graph
        .edge_references()
        .filter(|edge| edge.source() != edge.target())
        .map(|edge| (cmp::minmax(edge.source(), edge.target()), (weight(edge), edge.id())))
        .into_grouping_map()
        .max()
        .into_iter()
        .filter(|(_, (score, _))| cardinality == Cardinality::Maximum || *score >= 0)
        .collect::<BTreeMap<_, _>>();
    relevant.values().try_fold(0_i128, |total, &(score, _)| score.checked_abs().and_then(|held| total.checked_add(held)?.checked_add(held))).ok_or(NetworkError::Overflow)?;
    let network = UnGraphMap::<_, _>::from_edges(relevant.into_iter().map(|([left, right], arc)| (left, right, arc)));
    let pairs = max_weight_matching(&network, cardinality == Cardinality::Maximum, |edge| Ok::<_, !>(edge.weight().0), false).into_ok();
    Ok(pairs.into_iter().map(|(left, right)| network[(network.from_index(left), network.from_index(right))].1).collect())
}
