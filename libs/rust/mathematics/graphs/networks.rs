use core::fmt;
use core::hash::Hash;

use indexmap::IndexSet;
use itertools::Itertools as _;
use leiden_rs::LeidenError;
use nonempty_collections::NEVec;
use petgraph::data::{Element, FromElements as _};
use petgraph::graph::Graph;
use petgraph::visit::{EdgeRef as _, GraphBase, GraphProp, IntoEdgeReferences, IntoNodeIdentifiers};
use typed_floats::InvalidNumber;
use validated::Validated;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Network = IntoNodeIdentifiers + IntoEdgeReferences + GraphProp + GraphBase<NodeId: Ord + Hash + fmt::Debug, EdgeId: Ord + Hash + fmt::Debug>;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Refusal<N> {
    #[display("node {_0:?} is outside the network")]
    Missing(N),
    #[display("node {_0:?} is both source and sink")]
    Coincident(N),
}

#[derive(Debug, thiserror::Error)]
pub enum NetworkError<N, E>
where
    N: fmt::Debug,
    E: fmt::Debug,
{
    #[error("{}", .0.iter().format(", "))]
    Refused(NEVec<Refusal<N>>),
    #[error("turn from edge {:?} into edge {:?} at node {node:?} has an invalid cost", edges[0], edges[1])]
    Turn { edges: [E; 2], node: N, source: InvalidNumber },
    #[error(
        "power iteration did not converge within {} at {}",
        fmt::from_fn(|formatter| match convergence.max_iter {
            Some(bound) => write!(formatter, "{bound} iterations"),
            None => formatter.write_str("the default iteration count"),
        }),
        fmt::from_fn(|formatter| match convergence.tol {
            Some(tol) => write!(formatter, "tolerance {tol}"),
            None => formatter.write_str("the default tolerance"),
        })
    )]
    Unconverged { convergence: centrality::Convergence },
    #[error("summed edge weights overflow the integer range of the solver")]
    Overflow,
    #[error(transparent)]
    Partition(#[from] LeidenError),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn present<G>(graph: G, node: G::NodeId) -> Result<(), NetworkError<G::NodeId, G::EdgeId>>
where G: Network {
    graph.node_identifiers().contains(&node).ok_or_else(|| NetworkError::Refused(NEVec::new(Refusal::Missing(node))))
}

fn compact<G, W>(graph: G, nodes: &IndexSet<G::NodeId>, weight: impl Fn(G::EdgeRef) -> W) -> Graph<G::NodeId, W, G::EdgeType>
where G: Network {
    Graph::from_elements(nodes.iter().map(|&node| Element::Node { weight: node }).chain(arcs(graph, nodes).map(|(source, target, edge)| Element::Edge { source, target, weight: weight(edge) })))
}

fn indexed<G>(graph: G) -> IndexSet<G::NodeId>
where G: Network {
    let mut nodes = graph.node_identifiers().collect::<IndexSet<_>>();
    nodes.sort_unstable();
    nodes
}

fn arcs<G>(graph: G, nodes: &IndexSet<G::NodeId>) -> impl Iterator<Item = (usize, usize, G::EdgeRef)>
where G: Network {
    graph.edge_references().filter_map(|edge| Some((nodes.get_index_of(&edge.source())?, nodes.get_index_of(&edge.target())?, edge)))
}

fn locate<N>(nodes: &IndexSet<N>, node: N) -> Validated<usize, Refusal<N>>
where N: Hash + Eq + Copy {
    nodes.get_index_of(&node).ok_or(Refusal::Missing(node)).into()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod centrality;
pub mod connectivity;
pub mod flows;
pub mod partition;
pub mod paths;
pub mod spanning;
