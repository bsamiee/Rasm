use core::cell::Cell;
use core::f64::consts::{FRAC_PI_2, PI};
use core::hash::Hash;
use std::collections::HashMap;

use indexmap::IndexMap;
use nalgebra::{SVector, Unit};
use petgraph::Direction::{self, Incoming, Outgoing};
use petgraph::algo::astar;
use petgraph::data::{Element, FromElements as _};
use petgraph::stable_graph::StableGraph;
use petgraph::visit::{Control, EdgeRef as _, GraphBase, IntoEdgeReferences, IntoEdges, IntoEdgesDirected, Reversed, ReversedEdgeReference, Visitable};
use rustworkx_core::traversal::{DijkstraEvent, dijkstra_search};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use crate::{Failure, Network, NetworkError, present};

// --- [TYPES] ---------------------------------------------------------------------------

pub type Tree<G> = IndexMap<<G as GraphBase>::NodeId, Reached<<G as IntoEdgeReferences>::EdgeRef>>;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn catchment<G>(
    graph: G,
    source: G::NodeId,
    cost: impl Fn(G::EdgeRef) -> PositiveFinite,
    extent: impl Fn(G::EdgeRef, PositiveFinite) -> PositiveFinite,
    catchment: Catchment,
) -> Result<Tree<G>, Failure<G>>
where
    G: Network + IntoEdgesDirected,
{
    present(graph, [source]).ok().map_err(NetworkError::Refused).map(|_| search(graph, source, cost, extent, catchment))
}

pub(crate) fn search<G>(graph: G, source: G::NodeId, cost: impl Fn(G::EdgeRef) -> PositiveFinite, extent: impl Fn(G::EdgeRef, PositiveFinite) -> PositiveFinite, catchment: Catchment) -> Tree<G>
where G: Network + IntoEdgesDirected {
    fn settle<H, R>(
        graph: H,
        source: H::NodeId,
        travel: impl Fn(H::EdgeRef) -> R,
        cost: impl Fn(R) -> PositiveFinite,
        extent: impl Fn(R, PositiveFinite) -> PositiveFinite,
        Catchment { radius, tolerance, .. }: Catchment,
    ) -> IndexMap<H::NodeId, Reached<R>>
    where
        H: IntoEdges + Visitable<NodeId: Hash + Eq>,
        R: Copy,
    {
        let tolerance = tolerance.map_or_default(f64::from);
        let leg = Cell::new(None::<(R, f64, f64)>);
        let origin = Reached { distance: 0.0, extent: 0.0, paths: 1.0, predecessors: Vec::new() };
        let mut settled = IndexMap::from([(source, origin)]);
        let mut frontier = HashMap::<H::NodeId, Vec<(R, f64, f64, f64)>>::new();
        dijkstra_search(
            graph,
            [source],
            |edge| {
                let edge = travel(edge);
                let spent = cost(edge);
                leg.set(Some((edge, spent.get(), extent(edge, spent).get())));
                Ok::<f64, !>(spent.get())
            },
            |event| match event {
                DijkstraEvent::Discover(node, distance) => {
                    let tied = frontier.remove(&node).into_iter().flatten().filter(|&(_, arrival, _, _)| arrival <= distance || arrival - distance <= tolerance * distance);
                    let reached = tied.fold(None, |reached, (edge, _, spanned, paths)| match reached {
                        None => Some(Reached { distance, extent: spanned, paths, predecessors: vec![edge] }),
                        Some(Reached { extent: least, paths: counted, mut predecessors, .. }) => {
                            predecessors.push(edge);
                            Some(Reached { distance, extent: least.min(spanned), paths: counted + paths, predecessors })
                        }
                    });
                    match reached {
                        Some(reached) => {
                            settled.insert(node, reached);
                            Control::<()>::Continue
                        }
                        None if node == source => Control::Continue,
                        None => Control::Prune,
                    }
                }
                DijkstraEvent::EdgeRelaxed(from, to, _) | DijkstraEvent::EdgeNotRelaxed(from, to, _) => {
                    match leg.take().and_then(|(edge, step, span)| settled.get(&from).map(|before| (edge, before.distance + step, before.extent + span, before.paths))) {
                        Some((_, _, spanned, _)) if radius.is_some_and(|bound| spanned > bound.get()) => Control::Prune,
                        Some((edge, arrival, spanned, paths)) => {
                            frontier.entry(to).or_default().push((edge, arrival, spanned, paths));
                            Control::Continue
                        }
                        None => Control::Prune,
                    }
                }
                DijkstraEvent::ExamineEdge(..) | DijkstraEvent::Finish(_) => Control::Continue,
            },
        )
        .into_ok();
        settled
    }
    match catchment.direction {
        Outgoing => settle(graph, source, |edge| edge, cost, extent, catchment),
        Incoming => settle(Reversed(graph), source, ReversedEdgeReference::into_unreversed, cost, extent, catchment),
    }
}

pub fn route<G>(
    graph: G,
    source: G::NodeId,
    goal: impl Fn(G::NodeId) -> bool,
    cost: impl Fn(G::EdgeRef) -> PositiveFinite,
    estimate: impl Fn(G::NodeId) -> PositiveFinite,
) -> Result<Option<Route<G::EdgeRef>>, Failure<G>>
where
    G: Network + IntoEdges,
{
    present(graph, [source]).ok().map_err(NetworkError::Refused).map(|_| {
        astar(graph, source, goal, |edge| cost(edge).get(), |node| estimate(node).get()).and_then(|(distance, nodes)| {
            nodes.array_windows().map(|&[from, to]| graph.edges(from).filter(|edge| edge.target() == to).min_by_key(|&edge| cost(edge))).try_collect::<Vec<_>>().map(|steps| Route { distance, steps })
        })
    })
}

pub fn segments<G, const D: usize>(graph: G, tangents: impl Fn(G::EdgeRef) -> [Unit<SVector<f64, D>>; 2]) -> Result<StableGraph<G::EdgeId, PositiveFinite, G::EdgeType>, Failure<G>>
where G: Network {
    let mut ends = graph
        .edge_references()
        .enumerate()
        .flat_map(|(line, edge)| {
            let [start, end] = tangents(edge);
            [(edge.source(), Outgoing, line, edge.id(), start), (edge.target(), Incoming, line, edge.id(), -end)]
        })
        .collect::<Vec<_>>();
    ends.sort_by_key(|&(node, ..)| node);
    let turns = ends
        .chunk_by(|left, right| left.0 == right.0)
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
        .try_collect::<Vec<_>>()?;
    Ok(StableGraph::from_elements(graph.edge_references().map(|edge| Element::Node { weight: edge.id() }).chain(turns)))
}
