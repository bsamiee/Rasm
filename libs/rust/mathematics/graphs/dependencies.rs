use core::{fmt, iter};
use std::collections::{BTreeSet, HashMap};

use either::Either;
use itertools::Itertools as _;
use nonempty_collections::{NEBTreeSet, NEVec};
use petgraph::Direction;
use petgraph::acyclic::{Acyclic, AcyclicEdgeError};
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use petgraph::visit::EdgeRef as _;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Inputs {
    Extend,
    Replace,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Refusal {
    #[display("nodes outside the graph")]
    Missing,
    #[display("activities with negative duration")]
    Duration,
    #[display("activities with unrepresentable dates")]
    Date,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Connected<E> {
    pub added: Vec<EdgeIndex>,
    pub replaced: Vec<(NodeIndex, NodeIndex, E)>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum DependencyError {
    #[error("dependency cycles {}", paths.iter().map(|path| fmt::from_fn(move |formatter| match path {
        Either::Left(path) => write!(formatter, "{}", indices(iter::chain(path, path.first()), " -> ")),
        Either::Right((source, target)) => write!(formatter, "no path {} -> {}", source.index(), target.index()),
    })).format("; "))]
    Cycle { paths: NEVec<Either<Vec<NodeIndex>, (NodeIndex, NodeIndex)>> },
    #[error("{reason}: {}", indices(nodes, ", "))]
    Refused { reason: Refusal, nodes: NEBTreeSet<NodeIndex> },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn evaluation<N, E>(graph: StableDiGraph<N, E>) -> Result<Acyclic<StableDiGraph<N, E>>, DependencyError> { cycles::cycle(&graph).map_or_else(|| Ok(acyclic(graph)), Err) }

pub fn connect<N, E>(evaluation: &mut Acyclic<StableDiGraph<N, E>>, edges: impl IntoIterator<Item = (NodeIndex, NodeIndex, E)>, mode: Inputs) -> Result<Connected<E>, DependencyError>
where E: 'static {
    fn insert<N, E>(evaluation: &mut Acyclic<StableDiGraph<N, E>>, edges: impl IntoIterator<Item = (NodeIndex, NodeIndex, E)>) -> Result<Vec<EdgeIndex>, DependencyError>
    where E: 'static {
        let (added, refused): (Vec<_>, Vec<_>) = edges.into_iter().partition_map(|(source, target, weight)| match evaluation.try_add_edge(source, target, weight) {
            Ok(edge) => Either::Left(edge),
            Err(AcyclicEdgeError::Cycle(_) | AcyclicEdgeError::SelfLoop | AcyclicEdgeError::InvalidEdge) => Either::Right((source, target)),
        });
        match NEVec::try_from_vec(refused) {
            None => Ok(added),
            Some(refused) => {
                let cycle = cycles::refused(evaluation, refused);
                disconnect(evaluation, added);
                Err(cycle)
            }
        }
    }
    let edges = edges.into_iter().collect::<Vec<_>>();
    present(evaluation, edges.iter().flat_map(|&(source, target, _)| [source, target]))?;
    let graph = evaluation.inner();
    let incoming = match mode {
        Inputs::Extend => BTreeSet::new(),
        Inputs::Replace =>
            edges.iter().map(|&(_, target, _)| target).collect::<BTreeSet<_>>().into_iter().flat_map(|target| graph.edges_directed(target, Direction::Incoming).map(|edge| edge.id())).collect(),
    };
    let replaced = match &edges {
        [_, _, ..] => {
            let remaining = graph.filter_map(|_, _| Some(()), |edge, _| (!incoming.contains(&edge)).then_some(()));
            insert(&mut acyclic(remaining), edges.iter().map(|&(source, target, _)| (source, target, ())))?;
            Some(disconnect(evaluation, incoming.iter().copied()))
        }
        [] | [_] => None,
    };
    insert(evaluation, edges).map(|added| Connected { added, replaced: replaced.unwrap_or_else(|| disconnect(evaluation, incoming)) })
}

pub fn disconnect<N, E>(evaluation: &mut Acyclic<StableDiGraph<N, E>>, edges: impl IntoIterator<Item = EdgeIndex>) -> Vec<(NodeIndex, NodeIndex, E)> {
    edges
        .into_iter()
        .filter_map(|edge| {
            let (source, target) = evaluation.edge_endpoints(edge)?;
            evaluation.remove_edge(edge).map(|weight| (source, target, weight))
        })
        .collect()
}

pub fn remove<N, E>(evaluation: &mut Acyclic<StableDiGraph<N, E>>, node: NodeIndex) -> Option<(N, Vec<(NodeIndex, NodeIndex, E)>)> {
    let graph = evaluation.inner();
    let incident = graph
        .contains_node(node)
        .then(|| [Direction::Incoming, Direction::Outgoing].into_iter().flat_map(|direction| graph.edges_directed(node, direction)).map(|edge| edge.id()).collect::<Vec<_>>())?;
    let edges = disconnect(evaluation, incident);
    evaluation.remove_node(node).map(|weight| (weight, edges))
}

#[expect(clippy::expect_used, reason = "petgraph requires checked Acyclic::try_from for graphs and subgraphs acyclic by construction")]
fn acyclic<N, E>(graph: StableDiGraph<N, E>) -> Acyclic<StableDiGraph<N, E>> { Acyclic::try_from(graph).expect("an acyclic graph") }

fn present<N, E>(graph: &StableDiGraph<N, E>, nodes: impl IntoIterator<Item = NodeIndex>) -> Result<(), DependencyError> {
    NEBTreeSet::try_from_set(nodes.into_iter().filter(|&node| !graph.contains_node(node)).collect()).map_or(Ok(()), |nodes| Err(DependencyError::Refused { reason: Refusal::Missing, nodes }))
}

struct Order {
    nodes: Vec<NodeIndex>,
    ranks: HashMap<NodeIndex, usize>,
}

impl Order {
    fn new<N, E>(graph: &Acyclic<StableDiGraph<N, E>>) -> Self {
        let nodes: Vec<_> = graph.nodes_iter().collect();
        let ranks = nodes.iter().copied().zip(0..).collect();
        Self { nodes, ranks }
    }

    fn pass<V>(&self, direction: Direction, mut step: impl FnMut(NodeIndex, &[Option<V>]) -> V) -> Vec<Option<V>> {
        let slots = self.nodes.iter().copied().enumerate();
        let ordered = match direction {
            Direction::Outgoing => Either::Left(slots),
            Direction::Incoming => Either::Right(slots.rev()),
        };
        let mut values = iter::repeat_with(|| None).take(self.nodes.len()).collect::<Vec<_>>();
        ordered.for_each(|(index, node)| values[index] = Some(step(node, &values)));
        values
    }
}

fn indices<'nodes>(nodes: impl IntoIterator<Item = &'nodes NodeIndex>, separator: &'static str) -> impl fmt::Display { nodes.into_iter().map(|node| node.index()).format(separator) }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod critical;
pub mod cycles;
pub mod invalidation;
pub mod order;
