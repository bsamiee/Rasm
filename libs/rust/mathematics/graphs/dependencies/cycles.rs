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
    let loops = graph.node_indices().rev().filter(|&node| graph.contains_edge(node, node));
    let cycles = iter::once_with(move || johnson_simple_cycles(graph, None)).flat_map(move |mut search| iter::from_fn(move || search.next(graph)));
    loops.map(|node| vec![node]).chain(cycles.filter(|cycle| cycle.len() > 1))
}

#[must_use]
pub fn condensed<N, E>(graph: &StableDiGraph<N, E>) -> Acyclic<StableDiGraph<NEVec<NodeIndex>, EdgeIndex>> {
    let (blocks, membership) = components(graph);
    let links = graph.edge_references().filter_map(|edge| {
        let (source, target) = (membership[&edge.source()], membership[&edge.target()]);
        (source != target).then_some(Element::Edge { source, target, weight: edge.id() })
    });
    acyclic(StableDiGraph::from_elements(blocks.into_iter().filter_map(NEVec::try_from_vec).map(|weight| Element::Node { weight }).chain(links)))
}

#[must_use]
pub fn tear<N, E, K>(mut graph: StableDiGraph<N, E>, cost: impl Fn(&E) -> K) -> Torn<N, E>
where K: Ord {
    let (mut members, membership) = components(&graph);
    let mut kept = Acyclic::<DiGraph<(), ()>>::new();
    let mut positions = HashMap::new();
    let cut = graph
        .edge_references()
        .filter(|edge| membership[&edge.source()] == membership[&edge.target()])
        .sorted_by_cached_key(|edge| Reverse(cost(edge.weight())))
        .filter_map(|edge| {
            let [source, target] = [edge.source(), edge.target()].map(|node| *positions.entry(node).or_insert_with(|| Build::add_node(&mut kept, ())));
            kept.try_add_edge(source, target, ()).err().map(|(AcyclicEdgeError::Cycle(_) | AcyclicEdgeError::SelfLoop | AcyclicEdgeError::InvalidEdge)| (edge.id(), edge.source(), edge.target()))
        })
        .collect::<Vec<_>>();

    let mut torn = Vec::from_fn(members.len(), |_| Vec::new());
    cut.into_iter().for_each(|(edge, source, target)| torn[membership[&source]].extend(graph.remove_edge(edge).map(|weight| (source, target, weight))));
    let evaluation = acyclic(graph);
    members.iter_mut().for_each(Vec::clear);
    evaluation.nodes_iter().for_each(|node| members[membership[&node]].push(node));
    let blocks = iter::zip(members, torn).rev().filter_map(|(members, torn)| Some(Block { members: NEVec::try_from_vec(members)?, torn })).collect();
    Torn { evaluation, blocks }
}

fn components<N, E>(graph: &StableDiGraph<N, E>) -> (Vec<Vec<NodeIndex>>, HashMap<NodeIndex, usize>) {
    let blocks = kosaraju_scc(graph);
    let membership = blocks.iter().enumerate().flat_map(|(block, members)| members.iter().map(move |&node| (node, block))).collect();
    (blocks, membership)
}

pub(super) fn cycle<N, E>(graph: &StableDiGraph<N, E>) -> Option<DependencyError> {
    let (_, components) = components(graph);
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
