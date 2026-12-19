use core::convert::identity;
use core::f64::consts::{FRAC_PI_2, PI};
use core::iter;
use core::ops::Range;
use std::collections::BTreeMap;

use indexmap::IndexMap;
use itertools::Itertools as _;
use nalgebra::{SVector, Unit};
use ordered_float::OrderedFloat;
use petgraph::Direction::{self, Incoming, Outgoing};
use petgraph::algo::astar;
use petgraph::data::{Element, FromElements as _};
use petgraph::stable_graph::StableGraph;
use petgraph::visit::{EdgeRef, IntoEdges, IntoEdgesDirected, Visitable};
use smallvec::SmallVec;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use super::{Network, NetworkError, present};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Reached<R> {
    pub distance: f64,
    pub extent: f64,
    pub paths: f64,
    pub predecessors: R,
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

#[derive_where::derive_where(Default)]
pub(super) struct Paths<N, R> {
    pub(super) labels: Vec<(N, Reached<Range<usize>>)>,
    pub(super) predecessors: Vec<(usize, R)>,
    nodes: IndexMap<N, Arrivals>,
    tolerance: f64,
}

#[derive(Default)]
struct Arrivals {
    positions: SmallVec<[usize; 1]>,
    least_extent: Option<f64>,
    earlier_extent: Option<f64>,
}

impl<N: Copy, R> Paths<N, R> {
    pub(super) fn destinations(&self) -> impl Iterator<Item = (N, f64, impl Iterator<Item = usize> + Clone)> {
        self.nodes.iter().map(move |(&node, Arrivals { positions, .. })| {
            let nearest = self.labels[positions[0]].1.distance;
            (
                node,
                nearest,
                positions.iter().copied().take_while(move |&index| {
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
) -> Result<IndexMap<G::NodeId, Reached<Vec<G::EdgeRef>>>, NetworkError<G::NodeId, G::EdgeId>>
where
    G: Network + IntoEdgesDirected,
{
    present(graph, source)?;
    let mut paths = Paths::default();
    search(graph, source, cost, extent, identity, catchment, &mut paths);
    Ok(paths
        .destinations()
        .map(|(node, distance, arrivals)| {
            let (least_extent, count) = arrivals.clone().fold((f64::INFINITY, 0.0), |(least, count), index| {
                let reached = &paths.labels[index].1;
                (least.min(reached.extent), count + reached.paths)
            });
            let mut predecessors = arrivals.flat_map(|index| paths.predecessors[paths.labels[index].1.predecessors.clone()].iter().map(|&(_, edge)| edge)).collect::<Vec<_>>();
            predecessors.sort_unstable_by_key(EdgeRef::id);
            predecessors.dedup_by_key(|edge| edge.id());
            (node, Reached { distance, extent: least_extent, paths: count, predecessors })
        })
        .collect())
}

pub(super) fn search<G, R>(
    graph: G,
    source: G::NodeId,
    cost: impl Fn(G::EdgeRef) -> PositiveFinite,
    extent: impl Fn(G::EdgeRef, PositiveFinite) -> PositiveFinite,
    retain: impl Fn(G::EdgeRef) -> R,
    Catchment { radius, tolerance, direction }: Catchment,
    Paths { labels, predecessors, nodes, tolerance: relative }: &mut Paths<G::NodeId, R>,
) where
    G: Network + IntoEdgesDirected,
{
    *relative = tolerance.map_or_default(f64::from);
    labels.clear();
    predecessors.clear();
    nodes.clear();
    let point = |node, distance, spanned| (OrderedFloat(distance), OrderedFloat(radius.map_or(0.0, |_| spanned)), node);
    let mut frontier = BTreeMap::from([(point(source, 0.0, 0.0), (0.0, SmallVec::<[(usize, R); 1]>::new()))]);
    iter::from_fn(|| {
        let ((OrderedFloat(distance), _, node), (spanned, mut incoming)) = frontier.pop_first()?;
        let arrivals = nodes.entry(node).or_default();
        let earlier_extent = match arrivals.positions.last() {
            Some(&last) if labels[last].1.distance < distance => arrivals.least_extent,
            _ => arrivals.earlier_extent,
        };
        let dominated = earlier_extent.is_some_and(|known| radius.is_none() || known <= spanned);
        let accepted = !dominated
            || arrivals.positions.first().is_some_and(|&first| {
                let nearest = labels[first].1.distance;
                incoming.retain(|&mut (index, _)| index < first);
                !incoming.is_empty() && distance - nearest <= *relative * nearest
            });
        let position = accepted.then(|| {
            let position = labels.len();
            let paths = incoming.iter().map(|&(index, _)| labels[index].1.paths).reduce(|total, paths| total + paths).unwrap_or(1.0);
            let start = predecessors.len();
            predecessors.extend(incoming);
            labels.push((node, Reached { distance, extent: spanned, paths, predecessors: start..predecessors.len() }));
            arrivals.positions.push(position);
            arrivals.earlier_extent = earlier_extent;
            arrivals.least_extent = Some(arrivals.least_extent.map_or(spanned, |known| known.min(spanned)));
            position
        });
        position
            .into_iter()
            .flat_map(|position| graph.edges_directed(node, direction).map(move |edge| (position, edge)))
            .filter_map(|(position, edge)| {
                let next = match direction {
                    Outgoing => edge.target(),
                    Incoming => edge.source(),
                };
                let before = nodes.get(&next);
                let searchable = !matches!((radius, before), (None, Some(_)));
                (next != source && next != node && searchable).then_some((position, edge, next, before))
            })
            .filter_map(|(position, edge, next, before)| {
                let spent = cost(edge);
                let (arrival, covered) = (distance + spent.get(), spanned + extent(edge, spent).get());
                let plateau = arrival <= distance && before.and_then(|settled| settled.least_extent).is_some_and(|known| known <= covered);
                (radius.is_none_or(|bound| covered <= bound.get()) && !plateau).then_some((point(next, arrival, covered), covered, position, edge))
            })
            .for_each(|(key, covered, position, edge)| {
                let (least, before) = frontier.entry(key).or_insert_with(|| (covered, SmallVec::new()));
                *least = least.min(covered);
                before.push((position, retain(edge)));
            });
        Some(())
    })
    .for_each(drop);
}

pub fn route<G>(
    graph: G,
    source: G::NodeId,
    goal: impl Fn(G::NodeId) -> bool,
    cost: impl Fn(G::EdgeRef) -> PositiveFinite,
    estimate: impl Fn(G::NodeId) -> PositiveFinite,
) -> Result<Option<Route<G::EdgeRef>>, NetworkError<G::NodeId, G::EdgeId>>
where
    G: Network + IntoEdges + Visitable,
{
    present(graph, source)?;
    Ok(astar(graph, source, goal, |edge| cost(edge).get(), |node| estimate(node).get()).and_then(|(distance, nodes)| {
        nodes.array_windows().map(|&[from, to]| graph.edges(from).filter(|edge| edge.target() == to).min_by_key(|&edge| cost(edge))).collect::<Option<Vec<_>>>().map(|steps| Route { distance, steps })
    }))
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
        .flat_map(|meeting| meeting.iter().array_combinations())
        .filter(|[left, right]| left.3 != right.3)
        .filter_map(|[left, right]| match (graph.is_directed(), left.1, right.1) {
            (false, ..) | (true, Incoming, Outgoing) => Some((left, right)),
            (true, Outgoing, Incoming) => Some((right, left)),
            (true, Incoming, Incoming) | (true, Outgoing, Outgoing) => None,
        })
        .map(|(&(node, _, from, behind, leaving), &(_, _, to, ahead, entering))| {
            PositiveFinite::new((PI - leaving.angle(&*entering)) / FRAC_PI_2).map(|weight| Element::Edge { source: from, target: to, weight }).map_err(|source| NetworkError::Turn {
                edges: [behind, ahead],
                node,
                source,
            })
        })
        .process_results(|turns| StableGraph::from_elements(graph.edge_references().map(|edge| Element::Node { weight: edge.id() }).chain(turns)))
}
