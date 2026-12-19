use core::borrow::Borrow;
use core::iter;
use core::num::NonZero;
use std::collections::{BTreeMap, BTreeSet, HashMap};

use petgraph::Direction::{self, Incoming, Outgoing};
use petgraph::graph::Graph;
use petgraph::visit::{IntoEdgesDirected, Reversed};
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use rustworkx_core::centrality::{eigenvector_centrality, katz_centrality};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use super::paths::{Catchment, Paths, search};
use super::{Network, NetworkError, Refusal, compact, indexed};

// --- [MODELS] --------------------------------------------------------------------------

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
    let members = graph.node_identifiers().zip(0..).collect::<HashMap<_, _>>();
    let origins = origins
        .into_iter()
        .map(|node| *node.borrow())
        .map(|node| members.contains_key(&node).then_some(node).ok_or(Refusal::Missing(node)))
        .collect::<Validated<BTreeSet<_>, _>>()
        .ok()
        .map_err(NetworkError::Refused)?;
    let held = |node: G::NodeId| mass(node).get();
    let counted = |node: G::NodeId| match (graph.is_directed(), origins.contains(&node)) {
        (false, true) => 0.5,
        (true, _) | (false, false) => 1.0,
    };
    let blank = || vec![Centrality::default(); members.len()];
    let pass = |(mut total, mut dependency, mut tree): (Vec<Centrality>, Vec<(f64, f64)>, Paths<G::NodeId, ()>), &origin: &G::NodeId| {
        search(graph, origin, &cost, &extent, drop, catchment, &mut tree);
        dependency.clear();
        dependency.resize(tree.labels.len(), (0.0, 0.0));
        let own = tree.destinations().skip(1).fold(Centrality::default(), |own, (node, distance, arrivals)| {
            let weight = held(node);
            let pair = weight * counted(node);
            let paths = arrivals.clone().map(|index| tree.labels[index].1.paths).sum::<f64>();
            arrivals.for_each(|index| {
                dependency[index].0 = pair * (tree.labels[index].1.paths / paths);
            });
            own + Centrality { reach: weight, farness: weight * distance, gravity: weight * decay(distance), ..Centrality::default() }
        });
        let carrier = held(origin);
        tree.labels.iter().enumerate().skip(1).rev().for_each(|(position, (node, reached))| {
            let (endpoint, subsequent) = dependency[position];
            tree.predecessors[reached.predecessors.clone()].iter().for_each(|&(index, ())| {
                let share = &mut dependency[index].1;
                *share = (tree.labels[index].1.paths / reached.paths).mul_add(endpoint + subsequent, *share);
            });
            let between = &mut total[members[node]].betweenness;
            *between = carrier.mul_add(subsequent, *between);
        });
        total[members[&origin]] += own;
        (total, dependency, tree)
    };
    let total = origins
        .par_iter()
        .fold(|| (blank(), Vec::new(), Paths::default()), pass)
        .map(|(total, ..)| total)
        .reduce_with(|mut total, other| {
            iter::zip(&mut total, other).for_each(|(slot, part)| *slot += part);
            total
        })
        .unwrap_or_else(blank);
    Ok(members.into_iter().map(|(node, index)| (node, total[index])).collect())
}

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
    let nodes = indexed(graph);
    match nodes.first() {
        None => Ok(BTreeMap::new()),
        Some(_) => {
            let network = match direction {
                Outgoing => compact(Reversed(graph), &nodes, |edge| weight(edge.into_unreversed()).get()),
                Incoming => compact(graph, &nodes, |edge| weight(edge).get()),
            };
            let scores = solve(&network, convergence.max_iter.map(NonZero::get), convergence.tol.map(f64::from)).ok_or(NetworkError::Unconverged { convergence })?;
            Ok(nodes.into_iter().zip(scores).collect())
        }
    }
}
