use core::borrow::Borrow;
use core::{cmp, iter};
use std::collections::{BTreeMap, BTreeSet};

use itertools::Itertools as _;
use petgraph::algo::{PositiveMeasure, dinics};
use petgraph::data::{Element, FromElements as _};
use petgraph::graph::{Graph, NodeIndex};
use petgraph::graphmap::{DiGraphMap, UnGraphMap};
use petgraph::visit::{Bfs, EdgeRef as _, GraphProp, Walker as _};
use petgraph::{Directed, Undirected};
use rustworkx_core::max_weight_matching::max_weight_matching;
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use crate::connectivity::Cut;
use crate::{Network, NetworkError, Refusal, compact, locate};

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
    let compacted = compact(graph, |edge| capacity(edge).get());
    let supply = sources.into_iter().map(|node| *node.borrow()).collect::<BTreeSet<_>>();
    let demand = sinks.into_iter().map(|node| *node.borrow()).collect::<BTreeSet<_>>();
    let located = |nodes: &BTreeSet<G::NodeId>| nodes.iter().map(|&node| locate(&compacted, node)).collect::<Validated<Vec<_>, _>>();
    let coincident = supply.intersection(&demand).map(|&node| Validated::<(), _>::fail(Refusal::Coincident(node))).collect::<Validated<(), _>>();
    let (from, to) = located(&supply).map3(located(&demand), coincident, |from, to, ()| (from, to)).ok().map_err(NetworkError::Refused)?;
    let [origin, terminus] = [0, 1].map(|offset| NodeIndex::new(compacted.node_count() + offset));
    let arcs = compacted.raw_edges().iter().map(|arc| (arc.source(), arc.target(), Capacity(f128::from(arc.weight))));
    let network = Graph::<Option<G::NodeId>, Capacity, Directed>::from_elements(
        compacted.node_weights().copied().map(Some).chain([None, None]).map(|weight| Element::Node { weight }).chain(
            arcs.clone()
                .chain((!graph.is_directed()).then_some(arcs.map(|(source, target, weight)| (target, source, weight))).into_iter().flatten())
                .chain(from.into_iter().map(|source| (origin, source, Capacity(f128::INFINITY))))
                .chain(to.into_iter().map(|sink| (sink, terminus, Capacity(f128::INFINITY))))
                .map(|(source, target, weight)| Element::Edge { source: source.index(), target: target.index(), weight }),
        ),
    );
    let (_, flows) = dinics(&network, origin, terminus);
    let residual = DiGraphMap::<NodeIndex, ()>::from_edges(
        network
            .edge_references()
            .zip(&flows)
            .flat_map(|(arc, &flow)| [(flow < *arc.weight()).then_some((arc.source(), arc.target())), (flow > Capacity::zero()).then_some((arc.target(), arc.source()))].into_iter().flatten()),
    );
    let side = Bfs::new(&residual, origin).iter(&residual).filter_map(|node| network[node]).collect::<BTreeSet<_>>();
    let backward = (!graph.is_directed()).then(|| flows.iter().skip(compacted.edge_count())).into_iter().flatten().chain(iter::repeat(&Capacity(0.0)));
    let crossing = graph
        .edge_references()
        .zip(compacted.edge_weights())
        .filter(|(edge, _)| match (side.contains(&edge.source()), side.contains(&edge.target())) {
            (true, false) => true,
            (false, true) => !graph.is_directed(),
            (true, true) | (false, false) => false,
        })
        .map(|(edge, &bound)| (edge.id(), bound))
        .collect::<Vec<_>>();
    let value = crossing.iter().map(|&(_, bound)| f128::from(bound)).fold(0.0, core::ops::Add::add).cast::<f64>();
    Ok(Flow {
        cut: Cut { value, side, edges: crossing.into_iter().map(|(edge, _)| edge).collect() },
        flows: graph.edge_references().zip(iter::zip(&flows, backward)).map(|(edge, (forward, backward))| (edge.id(), (forward.0 - backward.0).cast::<f64>())).filter(|&(_, net)| net != 0.0).collect(),
    })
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
