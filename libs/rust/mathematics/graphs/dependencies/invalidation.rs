use core::iter;
use core::marker::PhantomData;
use std::collections::BTreeSet;

use petgraph::Direction;
use petgraph::acyclic::Acyclic;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use petgraph::visit::{Dfs, NodeIndexable as _, Reversed, VisitMap as _, Visitable};

use super::{DependencyError, acyclic, at, dense, entries, present};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Outcome {
    Unchanged,
    Changed,
    Failed,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub struct Ready<'id> {
    pub mut(self) node: NodeIndex,
    brand: PhantomData<fn(&'id ()) -> &'id ()>,
}

#[derive(Debug)]
pub struct Propagation<'graph, 'id, N, E> {
    graph: &'graph StableDiGraph<N, E>,
    pending: Vec<Option<(usize, Outcome)>>,
    dirty: BTreeSet<NodeIndex>,
    brand: PhantomData<fn(&'id ()) -> &'id ()>,
}

impl<'id, N, E> Propagation<'_, 'id, N, E> {
    pub fn finish(&mut self, Ready { node, .. }: Ready<'id>, outcome: Outcome) -> Vec<Ready<'id>> {
        let released = self.settle(node, outcome).collect();
        self.advance(released)
    }

    pub fn outstanding(&self) -> impl Iterator<Item = (NodeIndex, Outcome)> { entries(&self.pending).map(|(node, &(_, received))| (node, received)) }

    pub fn dirty(&self) -> impl Iterator<Item = NodeIndex> { self.dirty.iter().copied() }

    fn settle(&mut self, node: NodeIndex, outcome: Outcome) -> impl Iterator<Item = NodeIndex> {
        let slot = &mut self.pending[node.index()];
        *slot = slot.filter(|_| outcome == Outcome::Failed).map(|(inputs, _)| (inputs, outcome));
        let graph = self.graph;
        graph.neighbors_directed(node, Direction::Outgoing).filter(move |&target| match self.pending.get_mut(target.index()).and_then(Option::as_mut) {
            Some(pending) => {
                *pending = (pending.0 - 1, pending.1.max(outcome));
                pending.0 == 0
            }
            None if outcome == Outcome::Changed => {
                self.dirty.insert(target);
                false
            }
            None => false,
        })
    }

    fn advance(&mut self, mut released: Vec<NodeIndex>) -> Vec<Ready<'id>> {
        iter::from_fn(|| {
            released.pop().map(|node| match at(&self.pending, node) {
                Some((_, Outcome::Changed)) => Some(Ready { node, brand: PhantomData }),
                Some((_, received @ (Outcome::Unchanged | Outcome::Failed))) => {
                    released.extend(self.settle(node, received));
                    None
                }
                None => None,
            })
        })
        .flatten()
        .collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn reach<N, E>(evaluation: &Acyclic<StableDiGraph<N, E>>, nodes: impl IntoIterator<Item = NodeIndex>, direction: Direction) -> Result<Acyclic<StableDiGraph<&N, &E>>, DependencyError> {
    let nodes = nodes.into_iter().collect::<Vec<_>>();
    present(evaluation, nodes.iter().copied())?;
    let discovered = walk(evaluation, nodes, direction);
    Ok(acyclic(evaluation.filter_map(|node, weight| discovered.is_visited(&node).then_some(weight), |_, weight| Some(weight))))
}

pub fn propagate<'graph, N, E, R>(
    evaluation: &'graph Acyclic<StableDiGraph<N, E>>,
    dirty: impl IntoIterator<Item = NodeIndex>,
    requested: Option<&[NodeIndex]>,
    run: impl for<'id> FnOnce(Propagation<'graph, 'id, N, E>, Vec<Ready<'id>>) -> R,
) -> Result<R, DependencyError> {
    let dirty = dirty.into_iter().collect::<BTreeSet<_>>();
    present(evaluation, iter::chain(&dirty, requested.into_iter().flatten()).copied())?;
    let downstream = walk(evaluation, dirty.iter().copied(), Direction::Outgoing);
    let upstream = requested.map(|outputs| walk(evaluation, outputs.iter().copied(), Direction::Incoming));
    let member = |node: NodeIndex| downstream.is_visited(&node) && upstream.as_ref().is_none_or(|upstream| upstream.is_visited(&node));
    let pending = dense(
        evaluation.node_bound(),
        downstream.ones().map(NodeIndex::new).filter(|&node| member(node)).map(|node| {
            let inputs = evaluation.neighbors_directed(node, Direction::Incoming).filter(|&source| member(source)).count();
            (node, (inputs, dirty.get(&node).map_or(Outcome::Unchanged, |_| Outcome::Changed)))
        }),
    );
    let released = entries(&pending).filter_map(|(node, &(inputs, _))| (inputs == 0).then_some(node)).collect();
    let deferred = dirty.iter().copied().filter(|&node| !member(node)).collect();
    let mut propagation = Propagation { graph: evaluation.inner(), pending, dirty: deferred, brand: PhantomData };
    let ready = propagation.advance(released);
    Ok(run(propagation, ready))
}

fn walk<N, E>(graph: &StableDiGraph<N, E>, nodes: impl IntoIterator<Item = NodeIndex>, direction: Direction) -> <StableDiGraph<N, E> as Visitable>::Map {
    let mut search = Dfs::from_parts(nodes.into_iter().collect(), graph.visit_map());
    match direction {
        Direction::Outgoing => iter::from_fn(|| search.next(graph)).for_each(drop),
        Direction::Incoming => iter::from_fn(|| search.next(Reversed(graph))).for_each(drop),
    }
    search.discovered
}
