use core::convert::identity;
use core::f64::consts::{FRAC_PI_2, PI};
use core::iter;
use core::ops::ControlFlow;
use std::collections::BTreeMap;

use indexmap::IndexMap;
use itertools::Itertools as _;
use nalgebra::{SVector, Unit};
use ordered_float::OrderedFloat;
use petgraph::Direction::{self, Incoming, Outgoing};
use petgraph::algo::astar;
use petgraph::data::{Element, FromElements as _};
use petgraph::stable_graph::StableGraph;
use petgraph::visit::{EdgeRef, IntoEdges, IntoEdgesDirected};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use crate::{Network, NetworkError, present};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Reached<R> {
    pub distance: f64,
    pub extent: f64,
    pub paths: f64,
    pub predecessors: Vec<R>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Route<R> {
    pub distance: f64,
    pub steps: Vec<R>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Catchment {
    pub radius: Option<PositiveFinite> = None,
    pub tolerance: Option<StrictlyPositiveFinite> = None,
    pub direction: Direction = Outgoing,
}

pub(crate) struct Paths<N, R> {
    pub(crate) labels: Vec<(N, Reached<(usize, R)>)>,
    nodes: IndexMap<N, Vec<usize>>,
    tolerance: f64,
}

impl<N: Copy, R> Paths<N, R> {
    pub(crate) fn destinations(&self) -> impl Iterator<Item = (N, f64, impl Iterator<Item = usize> + Clone)> {
        self.nodes.iter().map(move |(&node, arrivals)| {
            let nearest = self.labels[arrivals[0]].1.distance;
            (
                node,
                nearest,
                arrivals.iter().copied().take_while(move |&index| {
                    let distance = self.labels[index].1.distance;
                    distance <= nearest || distance - nearest <= self.tolerance * nearest
                }),
            )
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn catchment<G>(
    graph: G,
    source: G::NodeId,
    cost: impl Fn(G::EdgeRef) -> PositiveFinite,
    extent: impl Fn(G::EdgeRef, PositiveFinite) -> PositiveFinite,
    catchment: Catchment,
) -> Result<IndexMap<G::NodeId, Reached<G::EdgeRef>>, NetworkError<G::NodeId, G::EdgeId>>
where
    G: Network + IntoEdgesDirected,
{
    present(graph, [source]).ok().map_err(NetworkError::Refused).map(|_| {
        let paths = search(graph, source, cost, extent, identity, catchment);
        paths
            .destinations()
            .map(|(node, distance, arrivals)| {
                let (least_extent, count) = arrivals.clone().fold((f64::INFINITY, 0.0), |(least, count), index| {
                    let reached = &paths.labels[index].1;
                    (least.min(reached.extent), count + reached.paths)
                });
                let mut predecessors = arrivals.flat_map(|index| paths.labels[index].1.predecessors.iter().map(|&(_, edge)| edge)).collect::<Vec<_>>();
                predecessors.sort_unstable_by_key(EdgeRef::id);
                predecessors.dedup_by_key(|edge| edge.id());
                (node, Reached { distance, extent: least_extent, paths: count, predecessors })
            })
            .collect()
    })
}

pub(crate) fn search<G, R>(
    graph: G,
    source: G::NodeId,
    cost: impl Fn(G::EdgeRef) -> PositiveFinite,
    extent: impl Fn(G::EdgeRef, PositiveFinite) -> PositiveFinite,
    retain: impl Fn(G::EdgeRef) -> R,
    Catchment { radius, tolerance, direction }: Catchment,
) -> Paths<G::NodeId, R>
where
    G: Network + IntoEdgesDirected,
{
    let tolerance = tolerance.map_or_default(f64::from);
    let point = |node, distance, spanned| (OrderedFloat(distance), OrderedFloat(radius.map_or(0.0, |_| spanned)), node);
    let frontier = BTreeMap::from([(point(source, 0.0, 0.0), (0.0, Vec::<(usize, R)>::new()))]);
    let settled = Paths { labels: Vec::new(), nodes: IndexMap::<G::NodeId, Vec<usize>>::new(), tolerance };
    match iter::repeat(()).try_fold((frontier, settled), |(mut frontier, mut settled), ()| match frontier.pop_first() {
        None => ControlFlow::Break((frontier, settled)),
        Some(((OrderedFloat(distance), _, node), (spanned, mut predecessors))) => {
            let arrivals = settled.nodes.entry(node).or_default();
            let dominated = arrivals.iter().any(|&index| {
                let known = &settled.labels[index].1;
                known.distance < distance && (radius.is_none() || known.extent <= spanned)
            });
            let accepted = !dominated
                || arrivals.first().is_some_and(|&first| {
                    let nearest = settled.labels[first].1.distance;
                    predecessors.retain(|&(index, _)| index < first);
                    !predecessors.is_empty() && distance - nearest <= tolerance * nearest
                });
            accepted
                .then(|| {
                    let position = settled.labels.len();
                    let paths = if predecessors.is_empty() { 1.0 } else { predecessors.iter().map(|&(index, _)| settled.labels[index].1.paths).sum() };
                    settled.labels.push((node, Reached { distance, extent: spanned, paths, predecessors }));
                    arrivals.push(position);
                    position
                })
                .into_iter()
                .for_each(|position| {
                    graph
                        .edges_directed(node, direction)
                        .filter_map(|edge| {
                            let next = match direction {
                                Outgoing => edge.target(),
                                Incoming => edge.source(),
                            };
                            let before = settled.nodes.get(&next);
                            let searchable = !matches!((radius, before), (None, Some(_)));
                            (next != source && next != node && searchable).then_some((edge, next, before))
                        })
                        .filter_map(|(edge, next, before)| {
                            let spent = cost(edge);
                            let (arrival, covered) = (distance + spent.get(), spanned + extent(edge, spent).get());
                            let plateau = arrival <= distance
                                && before.is_some_and(|prior| {
                                    prior.iter().any(|&index| {
                                        let known = &settled.labels[index].1;
                                        known.distance <= arrival && known.extent <= covered
                                    })
                                });
                            (radius.is_none_or(|bound| covered <= bound.get()) && !plateau).then_some((point(next, arrival, covered), covered, edge))
                        })
                        .for_each(|(key, covered, edge)| {
                            let (least, before) = frontier.entry(key).or_insert_with(|| (covered, Vec::new()));
                            *least = least.min(covered);
                            before.push((position, retain(edge)));
                        })
                });
            ControlFlow::Continue((frontier, settled))
        }
    }) {
        ControlFlow::Break((_, reached)) | ControlFlow::Continue((_, reached)) => reached,
    }
}

pub fn route<G>(
    graph: G,
    source: G::NodeId,
    goal: impl Fn(G::NodeId) -> bool,
    cost: impl Fn(G::EdgeRef) -> PositiveFinite,
    estimate: impl Fn(G::NodeId) -> PositiveFinite,
) -> Result<Option<Route<G::EdgeRef>>, NetworkError<G::NodeId, G::EdgeId>>
where
    G: Network + IntoEdges,
{
    present(graph, [source]).ok().map_err(NetworkError::Refused).map(|_| {
        astar(graph, source, goal, |edge| cost(edge).get(), |node| estimate(node).get()).and_then(|(distance, nodes)| {
            nodes
                .array_windows()
                .map(|&[from, to]| graph.edges(from).filter(|edge| edge.target() == to).min_by_key(|&edge| cost(edge)))
                .collect::<Option<Vec<_>>>()
                .map(|steps| Route { distance, steps })
        })
    })
}

pub fn segments<G, const D: usize>(
    graph: G,
    tangents: impl Fn(G::EdgeRef) -> [Unit<SVector<f64, D>>; 2],
) -> Result<StableGraph<G::EdgeId, PositiveFinite, G::EdgeType>, NetworkError<G::NodeId, G::EdgeId>>
where
    G: Network,
{
    let ends = graph
        .edge_references()
        .enumerate()
        .flat_map(|(line, edge)| {
            let [start, end] = tangents(edge);
            [(edge.source(), Outgoing, line, edge.id(), start), (edge.target(), Incoming, line, edge.id(), -end)]
        })
        .sorted_by_key(|&(node, ..)| node)
        .collect::<Vec<_>>();
    ends.chunk_by(|left, right| left.0 == right.0)
        .flat_map(|meeting| {
            meeting.iter().enumerate().flat_map(move |(order, &(node, arrival, from, behind, leaving))| {
                meeting
                    .iter()
                    .enumerate()
                    .filter(move |&(other, &(_, departure, _, ahead, _))| behind != ahead && if graph.is_directed() { (arrival, departure) == (Incoming, Outgoing) } else { order < other })
                    .map(move |(_, &(_, _, to, ahead, entering))| {
                        PositiveFinite::new((PI - leaving.angle(&*entering)) / FRAC_PI_2).map(|weight| Element::Edge { source: from, target: to, weight }).map_err(|source| NetworkError::Turn {
                            edges: [behind, ahead],
                            node,
                            source,
                        })
                    })
            })
        })
        .process_results(|turns| StableGraph::from_elements(graph.edge_references().map(|edge| Element::Node { weight: edge.id() }).chain(turns)))
}
