use core::fmt;
use core::hash::Hash;

use indexmap::IndexSet;
use itertools::Itertools as _;
use leiden_rs::LeidenError;
use nonempty_collections::NEVec;
use petgraph::graphmap::{NodeTrait, UnGraphMap};
use petgraph::visit::{EdgeRef as _, GraphBase, GraphProp, IntoEdgeReferences, IntoNodeIdentifiers};
use typed_floats::InvalidNumber;
use validated::Validated;

// --- [MODULES] -------------------------------------------------------------------------

pub mod centrality;
pub mod connectivity;
pub mod flows;
pub mod partition;
pub mod paths;
pub mod spanning;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Network = IntoNodeIdentifiers + IntoEdgeReferences + GraphProp + GraphBase<NodeId: Ord + Hash + fmt::Debug, EdgeId: Ord + Hash + fmt::Debug>;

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

#[derive(Debug)]
struct Topology<G: Network> {
    graph: G,
    nodes: IndexSet<G::NodeId>,
}

impl<G: Network> Topology<G> {
    fn new(graph: G) -> Self { Self { graph, nodes: graph.node_identifiers().sorted_unstable().collect() } }

    fn arcs(&self) -> impl Iterator<Item = (usize, usize, G::EdgeRef)> {
        self.graph.edge_references().filter_map(|edge| Some((self.nodes.get_index_of(&edge.source())?, self.nodes.get_index_of(&edge.target())?, edge)))
    }

    fn locate(&self, node: G::NodeId) -> Validated<usize, Refusal<G::NodeId>> { self.nodes.get_index_of(&node).ok_or(Refusal::Missing(node)).into() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn undirected<N, W>(nodes: impl IntoIterator<Item = N>, links: impl IntoIterator<Item = ([N; 2], W)>) -> UnGraphMap<N, W>
where N: NodeTrait {
    let nodes = nodes.into_iter();
    let links = links.into_iter().sorted_unstable_by_key(|&(ends, _)| ends);
    let mut graph = UnGraphMap::with_capacity(nodes.size_hint().0, links.len());
    nodes.for_each(|node| {
        graph.add_node(node);
    });
    graph.extend(links.map(|([from, to], weight)| (from, to, weight)));
    graph
}
