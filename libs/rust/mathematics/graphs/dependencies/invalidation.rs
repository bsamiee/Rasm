use core::iter;
use core::marker::PhantomData;
use std::collections::{BTreeMap, BTreeSet, HashSet};

use petgraph::Direction;
use petgraph::acyclic::Acyclic;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use petgraph::visit::{Dfs, NodeFiltered, Reversed};

use super::{DependencyError, acyclic, present};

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
    pending: BTreeMap<NodeIndex, (usize, Outcome)>,
    dirty: BTreeSet<NodeIndex>,
    released: Vec<NodeIndex>,
    brand: PhantomData<fn(&'id ()) -> &'id ()>,
}

impl<'id, N, E> Propagation<'_, 'id, N, E> {
    pub fn finish(&mut self, Ready { node, .. }: Ready<'id>, outcome: Outcome) -> Vec<Ready<'id>> {
        self.settle(node, outcome);
        self.advance()
    }

    pub fn outstanding(&self) -> impl Iterator<Item = (NodeIndex, Outcome)> { self.pending.iter().map(|(&node, &(_, outcome))| (node, outcome)) }

    pub fn dirty(&self) -> impl Iterator<Item = NodeIndex> { self.dirty.iter().copied() }

    fn settle(&mut self, node: NodeIndex, outcome: Outcome) {
        match outcome {
            Outcome::Failed => self.pending.insert(node, (0, outcome)),
            Outcome::Changed | Outcome::Unchanged => self.pending.remove(&node),
        };
        self.graph.neighbors(node).for_each(|target| match self.pending.get_mut(&target) {
            Some((inputs, received)) => {
                *inputs -= 1;
                *received = (*received).max(outcome);
                self.released.extend((*inputs == 0).then_some(target));
            }
            None if outcome == Outcome::Changed => {
                self.dirty.insert(target);
            }
            None => (),
        });
    }

    fn advance(&mut self) -> Vec<Ready<'id>> {
        iter::from_fn(|| {
            self.released.pop().map(|node| match self.pending[&node].1 {
                Outcome::Changed => Some(Ready { node, brand: PhantomData }),
                received @ (Outcome::Unchanged | Outcome::Failed) => {
                    self.settle(node, received);
                    None
                }
            })
        })
        .flatten()
        .collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn reach<N, E>(evaluation: &Acyclic<StableDiGraph<N, E>>, nodes: impl IntoIterator<Item = NodeIndex>, direction: Direction) -> Result<Acyclic<StableDiGraph<&N, &E>>, DependencyError> {
    let NodeFiltered(graph, includes) = reachable(evaluation, nodes, direction)?;
    Ok(acyclic(graph.filter_map(|node, weight| includes(node).then_some(weight), |_, weight| Some(weight))))
}

pub fn reachable<N, E>(
    evaluation: &Acyclic<StableDiGraph<N, E>>,
    nodes: impl IntoIterator<Item = NodeIndex>,
    direction: Direction,
) -> Result<NodeFiltered<&StableDiGraph<N, E>, impl Fn(NodeIndex) -> bool + 'static>, DependencyError> {
    let nodes = nodes.into_iter().collect::<Vec<_>>();
    present(evaluation, nodes.iter().copied())?;
    let discovered = walk(evaluation, nodes, direction);
    Ok(NodeFiltered::from_fn(evaluation.inner(), move |node| discovered.contains(&node)))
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
    let member = |node: NodeIndex| downstream.contains(&node) && upstream.as_ref().is_none_or(|upstream| upstream.contains(&node));
    let pending = downstream
        .iter()
        .copied()
        .filter(|&node| member(node))
        .map(|node| {
            let inputs = evaluation.neighbors_directed(node, Direction::Incoming).filter(|&source| member(source)).count();
            let received = dirty.get(&node).map_or(Outcome::Unchanged, |_| Outcome::Changed);
            (node, (inputs, received))
        })
        .collect::<BTreeMap<_, _>>();
    let released = pending.iter().filter_map(|(&node, &(inputs, _))| (inputs == 0).then_some(node)).collect();
    let deferred = dirty.iter().copied().filter(|&node| !member(node)).collect();
    let mut propagation = Propagation { graph: evaluation.inner(), pending, dirty: deferred, released, brand: PhantomData };
    let ready = propagation.advance();
    Ok(run(propagation, ready))
}

fn walk<N, E>(graph: &StableDiGraph<N, E>, nodes: impl IntoIterator<Item = NodeIndex>, direction: Direction) -> HashSet<NodeIndex> {
    let mut search = Dfs::from_parts(nodes.into_iter().collect(), HashSet::new());
    match direction {
        Direction::Outgoing => iter::from_fn(|| search.next(graph)).for_each(drop),
        Direction::Incoming => iter::from_fn(|| search.next(Reversed(graph))).for_each(drop),
    }
    search.discovered
}
