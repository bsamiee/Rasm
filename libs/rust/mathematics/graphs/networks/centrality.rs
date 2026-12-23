use core::borrow::Borrow;
use core::iter;
use core::num::NonZero;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::OnceLock;

use petgraph::Direction::{self, Incoming, Outgoing};
use petgraph::data::{Element, FromElements as _};
use petgraph::graph::Graph;
use petgraph::visit::IntoEdgesDirected;
use rayon::iter::ParallelIterator as _;
use rayon::slice::ParallelSlice as _;
use rustworkx_core::centrality::{eigenvector_centrality, katz_centrality};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use super::paths::{Catchment, Search};
use super::{Network, NetworkError, Refusal, Topology};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, PartialEq, derive_more::Add, derive_more::AddAssign)]
pub struct Centrality {
    pub reach: f64,
    pub farness: f64,
    pub gravity: f64,
    pub betweenness: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Convergence {
    pub max_iter: Option<NonZero<usize>> = None,
    pub tol: Option<StrictlyPositiveFinite> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GEODESIC]

pub fn geodesic<G>(
    graph: G,
    origins: impl IntoIterator<Item: Borrow<G::NodeId>>,
    cost: impl Fn(G::EdgeRef) -> PositiveFinite + Sync,
    extent: impl Fn(G::EdgeRef, PositiveFinite) -> PositiveFinite + Sync,
    mass: impl Fn(G::NodeId) -> PositiveFinite + Sync,
    decay: impl Fn(f64) -> f64 + Sync,
    catchment: Catchment,
) -> Result<BTreeMap<G::NodeId, Centrality>, NetworkError<G::NodeId, G::EdgeId>>
where
    G: Network + IntoEdgesDirected + Sync,
    G::NodeId: Send + Sync,
{
    let nodes = graph.node_identifiers().collect::<Vec<_>>();
    let members = nodes.iter().copied().zip(0..).collect::<HashMap<_, _>>();
    let origins = origins
        .into_iter()
        .map(|node| *node.borrow())
        .map(|node| members.contains_key(&node).then_some(node).ok_or(Refusal::Missing(node)))
        .collect::<Validated<BTreeSet<_>, _>>()
        .ok()
        .map_err(NetworkError::Refused)?;

    let directed = graph.is_directed();
    let weights = nodes.iter().map(|_| OnceLock::new()).collect::<Vec<_>>();
    let measured = |slot: usize, node| {
        *weights[slot].get_or_init(|| {
            let held = mass(node).get();
            let pair = match (directed, origins.contains(&node)) {
                (false, true) => held * 0.5,
                (true, _) | (false, false) => held,
            };
            (held, pair)
        })
    };

    let blank = || vec![Centrality::default(); members.len()];
    let pass = |(mut total, mut dependency, mut tree): (Vec<Centrality>, Vec<(f64, f64)>, Search<G::NodeId, ()>), &origin: &G::NodeId| {
        tree.run(graph, origin, &cost, &extent, drop, catchment);
        dependency.clear();
        dependency.resize(tree.labels.len(), (0.0, 0.0));
        let own = tree.destinations().skip(1).fold(Centrality::default(), |own, (node, distance, arrivals)| {
            let (weight, pair) = measured(members[&node], node);
            let paths = arrivals.clone().map(|index| tree.labels[index].1.paths).sum::<f64>();
            arrivals.for_each(|index| {
                dependency[index].0 = pair * (tree.labels[index].1.paths / paths);
            });
            own + Centrality { reach: weight, farness: weight * distance, gravity: weight * decay(distance), ..Centrality::default() }
        });
        let slot = members[&origin];
        let (carrier, _) = measured(slot, origin);
        tree.labels.iter().enumerate().skip(1).rev().for_each(|(position, (node, reached))| {
            let (endpoint, subsequent) = dependency[position];
            tree.predecessors[reached.predecessors.clone()].iter().for_each(|&(index, ())| {
                let share = &mut dependency[index].1;
                *share = (tree.labels[index].1.paths / reached.paths).mul_add(endpoint + subsequent, *share);
            });
            let between = &mut total[members[node]].betweenness;
            *between = carrier.mul_add(subsequent, *between);
        });
        total[slot] += own;
        (total, dependency, tree)
    };
    let ordered = origins.iter().copied().collect::<Vec<_>>();
    let width = ordered.len().div_ceil(rayon::current_num_threads()).max(1);
    let total = ordered
        .par_chunks(width)
        .map(|batch| batch.iter().fold((blank(), Vec::new(), Search::default()), pass))
        .map(|(total, ..)| total)
        .reduce_with(|mut total, other| {
            iter::zip(&mut total, other).for_each(|(slot, part)| *slot += part);
            total
        })
        .unwrap_or_else(blank);
    Ok(iter::zip(nodes, total).collect())
}

// --- [SPECTRAL]

pub fn eigenvector<G>(graph: G, weight: impl Fn(G::EdgeRef) -> PositiveFinite, direction: Direction, convergence: Convergence) -> Result<BTreeMap<G::NodeId, f64>, NetworkError<G::NodeId, G::EdgeId>>
where G: Network {
    power(graph, weight, direction, convergence, |network, limit, tolerance| eigenvector_centrality(network, |edge| Ok::<f64, !>(*edge.weight()), limit, tolerance).into_ok())
}

pub fn katz<G>(
    graph: G,
    weight: impl Fn(G::EdgeRef) -> PositiveFinite,
    mass: impl Fn(G::NodeId) -> PositiveFinite,
    alpha: PositiveFinite,
    direction: Direction,
    convergence: Convergence,
) -> Result<BTreeMap<G::NodeId, f64>, NetworkError<G::NodeId, G::EdgeId>>
where
    G: Network,
{
    power(graph, weight, direction, convergence, |network, limit, tolerance| {
        let masses = network.node_weights().map(|&node| mass(node).get()).collect::<Vec<_>>();
        match masses.iter().find(|&&held| held != 0.0) {
            None => Some(masses),
            Some(_) => katz_centrality(network, |edge| Ok::<f64, !>(*edge.weight()), Some(alpha.get()), Some(masses.into_iter().enumerate().collect()), None, limit, tolerance).into_ok(),
        }
    })
}

fn power<G>(
    graph: G,
    weight: impl Fn(G::EdgeRef) -> PositiveFinite,
    direction: Direction,
    convergence: Convergence,
    solve: impl FnOnce(&Graph<G::NodeId, f64, G::EdgeType>, Option<usize>, Option<f64>) -> Option<Vec<f64>>,
) -> Result<BTreeMap<G::NodeId, f64>, NetworkError<G::NodeId, G::EdgeId>>
where
    G: Network,
{
    let topology = Topology::new(graph);
    match topology.nodes.first() {
        None => Ok(BTreeMap::new()),
        Some(_) => {
            let arcs = topology.arcs().map(|(source, target, edge)| {
                let (source, target) = match direction {
                    Outgoing => (target, source),
                    Incoming => (source, target),
                };
                Element::Edge { source, target, weight: weight(edge).get() }
            });
            let network = Graph::from_elements(topology.nodes.iter().map(|&node| Element::Node { weight: node }).chain(arcs));
            let scores = solve(&network, convergence.max_iter.map(NonZero::get), convergence.tol.map(f64::from)).ok_or(NetworkError::Unconverged { convergence })?;
            Ok(topology.nodes.into_iter().zip(scores).collect())
        }
    }
}
