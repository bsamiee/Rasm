use core::borrow::Borrow;
use core::num::NonZero;
use core::{fmt, iter};
use std::collections::{BTreeMap, BTreeSet};

use petgraph::Direction::{self, Incoming, Outgoing};
use petgraph::EdgeType;
use petgraph::graph::Graph;
use petgraph::visit::{IntoEdgesDirected, Reversed};
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use rustworkx_core::centrality::{eigenvector_centrality, katz_centrality};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use crate::paths::{Catchment, search};
use crate::{Network, NetworkError, compact, present};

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
    let origins = present(graph, origins.into_iter().map(|node| *node.borrow())).ok().map_err(NetworkError::Refused)?.into_iter().collect::<BTreeSet<_>>();
    let held = |node: G::NodeId| mass(node).get();
    let counted = |node: G::NodeId| match (graph.is_directed(), origins.contains(&node)) {
        (false, true) => 0.5,
        (true, _) | (false, false) => 1.0,
    };
    let blank = || vec![Centrality::default(); graph.node_bound()];
    let pass = |(mut total, mut dependency): (Vec<Centrality>, Vec<(f64, f64)>), &origin: &G::NodeId| {
        let tree = search(graph, origin, &cost, &extent, drop, catchment);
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
            reached.predecessors.iter().for_each(|&(index, ())| {
                let share = &mut dependency[index].1;
                *share = (tree.labels[index].1.paths / reached.paths).mul_add(endpoint + subsequent, *share);
            });
            let between = &mut total[graph.to_index(*node)].betweenness;
            *between = carrier.mul_add(subsequent, *between);
        });
        total[graph.to_index(origin)] += own;
        (total, dependency)
    };
    let total = origins.par_iter().fold(|| (blank(), Vec::new()), pass).map(|(total, _)| total).reduce(blank, |mut total, other| {
        iter::zip(&mut total, other).for_each(|(slot, part)| *slot += part);
        total
    });
    Ok(graph.node_identifiers().map(|node| (node, total[graph.to_index(node)])).collect())
}

pub fn eigenvector<G>(graph: G, weight: impl Fn(G::EdgeRef) -> PositiveFinite, direction: Direction, convergence: Convergence) -> Result<BTreeMap<G::NodeId, f64>, NetworkError<G::NodeId, G::EdgeId>>
where G: Network {
    let network = match direction {
        Outgoing => compact(Reversed(graph), |edge| weight(edge.into_unreversed()).get()),
        Incoming => compact(graph, |edge| weight(edge).get()),
    };
    let scores = eigenvector_centrality(&network, |edge| Ok::<f64, !>(*edge.weight()), convergence.max_iter.map(NonZero::get), convergence.tol.map(f64::from)).into_ok();
    scored(&network, scores, convergence)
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
    let network = match direction {
        Outgoing => compact(Reversed(graph), |edge| weight(edge.into_unreversed()).get()),
        Incoming => compact(graph, |edge| weight(edge).get()),
    };
    let scores = Some(network.node_weights().map(|&node| mass(node).get()).collect::<Vec<_>>()).filter(|masses| masses.iter().any(|&held| held != 0.0)).map_or_else(
        || Some(vec![0.0; network.node_count()]),
        |masses| {
            katz_centrality(
                &network,
                |edge| Ok::<f64, !>(*edge.weight()),
                Some(alpha.get()),
                Some(masses.into_iter().enumerate().collect()),
                None,
                convergence.max_iter.map(NonZero::get),
                convergence.tol.map(f64::from),
            )
            .into_ok()
        },
    );
    scored(&network, scores, convergence)
}

fn scored<N, E, Ty>(network: &Graph<N, f64, Ty>, scores: Option<Vec<f64>>, convergence: Convergence) -> Result<BTreeMap<N, f64>, NetworkError<N, E>>
where
    N: Ord + Copy + fmt::Debug,
    E: fmt::Debug,
    Ty: EdgeType,
{
    match (network.node_count(), scores) {
        (0, _) => Ok(BTreeMap::new()),
        (_, None) => Err(NetworkError::Unconverged { convergence }),
        (_, Some(scores)) => Ok(network.node_weights().copied().zip(scores).collect()),
    }
}
