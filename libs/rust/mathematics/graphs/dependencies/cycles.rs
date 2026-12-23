use core::cmp::Reverse;
use core::iter;
use std::collections::HashMap;

use itertools::{Either, Itertools as _};
use nonempty_collections::{IntoIteratorExt as _, IntoNonEmptyIterator as _, NEVec, NonEmptyIterator};
use petgraph::acyclic::{Acyclic, AcyclicEdgeError};
use petgraph::algo::{astar, kosaraju_scc};
use petgraph::data::{Build, Element, FromElements as _};
use petgraph::graph::DiGraph;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _, NodeFiltered};
use rustworkx_core::connectivity::johnson_simple_cycles;

use super::{DependencyError, acyclic};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Block<E> {
    pub members: NEVec<NodeIndex>,
    pub torn: Vec<(NodeIndex, NodeIndex, E)>,
}

#[derive(Debug, Clone)]
pub struct Torn<N, E> {
    pub evaluation: Acyclic<StableDiGraph<N, E>>,
    pub blocks: Vec<Block<E>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn simple<N, E>(graph: &StableDiGraph<N, E>) -> impl Iterator<Item = Vec<NodeIndex>> {
    let loops = graph.node_indices().filter(|&node| graph.contains_edge(node, node)).collect::<Vec<_>>();
    let mut cycles = johnson_simple_cycles(graph, None);
    loops.into_iter().rev().map(|node| vec![node]).chain(iter::from_fn(move || cycles.next(graph)).filter(|cycle| cycle.len() > 1))
}

#[must_use]
pub fn condensed<N, E>(graph: &StableDiGraph<N, E>) -> Acyclic<StableDiGraph<NEVec<NodeIndex>, EdgeIndex>> {
    let blocks = kosaraju_scc(graph).into_iter().filter_map(NEVec::try_from_vec).collect::<Vec<_>>();
    let membership = blocks.iter().enumerate().flat_map(|(block, members)| members.iter().map(move |&node| (node, block))).collect::<HashMap<_, _>>();
    let links = graph.edge_references().filter_map(|edge| {
        let (source, target) = (membership[&edge.source()], membership[&edge.target()]);
        (source != target).then_some(Element::Edge { source, target, weight: edge.id() })
    });
    acyclic(StableDiGraph::from_elements(blocks.into_iter().map(|weight| Element::Node { weight }).chain(links)))
}

#[must_use]
pub fn tear<N, E, K>(mut graph: StableDiGraph<N, E>, cost: impl Fn(&E) -> K) -> Torn<N, E>
where K: Ord {
    let components = components(&graph);
    let mut kept = Acyclic::<DiGraph<(), ()>>::new();
    let positions = graph
        .node_indices()
        .filter(|&node| graph.neighbors(node).any(|target| node != target && components[&node] == components[&target]))
        .map(|node| (node, Build::add_node(&mut kept, ())))
        .collect::<HashMap<_, _>>();

    let cut = graph
        .edge_references()
        .filter(|edge| components[&edge.source()] == components[&edge.target()])
        .sorted_by_cached_key(|edge| Reverse(cost(edge.weight())))
        .filter_map(|edge| match (edge.source(), edge.target()) {
            (source, target) if source == target => Some((edge.id(), source, target)),
            (source, target) => kept
                .try_add_edge(positions[&source], positions[&target], ())
                .err()
                .map(|(AcyclicEdgeError::Cycle(_) | AcyclicEdgeError::SelfLoop | AcyclicEdgeError::InvalidEdge)| (edge.id(), source, target)),
        })
        .collect::<Vec<_>>();

    let mut torn = cut.into_iter().filter_map(|(edge, source, target)| graph.remove_edge(edge).map(|weight| (components[&source], (source, target, weight)))).into_group_map();
    let evaluation = acyclic(graph);
    let blocks = evaluation
        .nodes_iter()
        .map(|node| (components[&node], node))
        .into_group_map()
        .into_iter()
        .sorted_unstable_by_key(|&(component, _)| component)
        .filter_map(|(component, members)| Some(Block { members: NEVec::try_from_vec(members)?, torn: torn.remove(&component).unwrap_or_default() }))
        .collect();
    Torn { evaluation, blocks }
}

fn components<N, E>(graph: &StableDiGraph<N, E>) -> HashMap<NodeIndex, usize> {
    kosaraju_scc(graph).into_iter().rev().enumerate().flat_map(|(component, members)| members.into_iter().map(move |node| (node, component))).collect()
}

pub(super) fn cycle<N, E>(graph: &StableDiGraph<N, E>) -> Option<DependencyError> {
    let components = components(graph);
    graph
        .edge_references()
        .filter_map(|edge| {
            let component = components[&edge.source()];
            (component == components[&edge.target()]).then_some((component, edge.source(), edge.target()))
        })
        .unique_by(|&(component, ..)| component)
        .map(|(component, source, target)| path(graph, |node| components[&node] == component, target, source))
        .try_into_nonempty_iter()
        .map(NonEmptyIterator::collect::<NEVec<_>>)
        .map(|paths| DependencyError::Cycle { paths })
}

pub(super) fn refused<N, E>(evaluation: &Acyclic<StableDiGraph<N, E>>, edges: NEVec<(NodeIndex, NodeIndex)>) -> DependencyError {
    DependencyError::Cycle {
        paths: edges
            .into_nonempty_iter()
            .map(|(source, target)| {
                let window = evaluation.get_position(target)..=evaluation.get_position(source);
                path(evaluation, |node| window.contains(&evaluation.get_position(node)), target, source)
            })
            .collect(),
    }
}

fn path<N, E>(graph: &StableDiGraph<N, E>, members: impl Fn(NodeIndex) -> bool, start: NodeIndex, goal: NodeIndex) -> Either<Vec<NodeIndex>, (NodeIndex, NodeIndex)> {
    astar(&NodeFiltered::from_fn(graph, members), start, |node| node == goal, |_| 1_usize, |_| 0_usize).map_or(Either::Right((start, goal)), |(_, path)| Either::Left(path))
}
