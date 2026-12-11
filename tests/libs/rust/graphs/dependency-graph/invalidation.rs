use core::{assert_matches, iter};
use std::collections::{BTreeMap, BTreeSet};

use nonempty_collections::NEBTreeSet;
use petgraph::Direction;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use proptest::property_test;
use rasm_dependency_graph::{DependencyError, Outcome, Refusal, evaluation, propagate, reach};

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn stronger(held: Outcome, input: Outcome) -> Outcome {
    match (held, input) {
        (Outcome::Failed, Outcome::Failed | Outcome::Changed | Outcome::Unchanged) | (Outcome::Changed | Outcome::Unchanged, Outcome::Failed) => Outcome::Failed,
        (Outcome::Changed, Outcome::Changed | Outcome::Unchanged) | (Outcome::Unchanged, Outcome::Changed) => Outcome::Changed,
        (Outcome::Unchanged, Outcome::Unchanged) => Outcome::Unchanged,
    }
}

#[test]
fn reach_slices_forward_and_backward_subgraphs_and_refuses_missing_nodes() -> Result<(), Failure> {
    let mut graph = StableDiGraph::<&str, ()>::new();
    let [root, left, right, leaf, isolated] = ["root", "left", "right", "leaf", "isolated"].map(|name| graph.add_node(name));
    graph.extend_with_edges([(root, left), (root, right), (left, leaf)]);
    let network = evaluation(graph)?;
    let forward = reach(&network, [left], Direction::Outgoing)?;
    assert_eq!(forward.node_weights().copied().copied().collect::<BTreeSet<_>>(), BTreeSet::from(["left", "leaf"]), "forward reach from left");
    let backward = reach(&network, [leaf], Direction::Incoming)?;
    assert_eq!(backward.node_weights().copied().copied().collect::<BTreeSet<_>>(), BTreeSet::from(["root", "left", "leaf"]), "backward reach from leaf");
    assert_eq!(reach(&network, [isolated], Direction::Outgoing)?.node_count(), 1, "isolated node reaches only itself");
    let missing = NodeIndex::new(99);
    let refused = DependencyError::Refused { reason: Refusal::Missing, nodes: NEBTreeSet::new(missing) };
    assert_matches!(reach(&network, [missing], Direction::Outgoing), Err(error) if error == refused, "missing seed refused");
    assert_eq!(propagate(&network, [missing], None, |_, _| ()), Err(refused.clone()), "missing dirty node refused");
    assert_eq!(propagate(&network, [root], Some(&[missing]), |_, _| ()), Err(refused), "missing requested node refused");
    Ok(())
}

#[property_test]
fn propagation_matches_reachability_lattice_with_requested_slice_dirty_and_outstanding(
    #[strategy = (1_usize..10).prop_flat_map(|count| (
        proptest::collection::vec(proptest::bool::weighted(0.3), count),
        proptest::collection::vec(proptest::sample::select(&[Outcome::Unchanged, Outcome::Changed, Outcome::Failed][..]), count),
        proptest::collection::vec(proptest::bool::weighted(0.35), count * (count - 1) / 2),
        proptest::option::of(proptest::collection::vec(proptest::bool::weighted(0.4), count)),
    ))]
    (dirty, outcomes, edges, requested_mask): (Vec<bool>, Vec<Outcome>, Vec<bool>, Option<Vec<bool>>),
) {
    let count = dirty.len();
    let pairs = (0..count).flat_map(|source| (source + 1..count).map(move |target| (source, target)));
    let linked = Vec::from_iter(pairs.zip(&edges).filter(|(_, linked)| **linked).map(|(pair, _)| pair));
    let mut graph = StableDiGraph::<(), ()>::new();
    let nodes = Vec::from_iter(iter::repeat_with(|| graph.add_node(())).take(count));
    graph.extend_with_edges(linked.iter().map(|&(source, target)| (nodes[source], nodes[target])));
    let network = evaluation(graph)?;
    let marked = Vec::from_iter(dirty.iter().enumerate().filter(|(_, flag)| **flag).map(|(node, _)| nodes[node]));
    let requested_vec: Option<Vec<NodeIndex>> = requested_mask.as_ref().map(|mask| mask.iter().enumerate().filter(|(_, flag)| **flag).map(|(node, _)| nodes[node]).collect());
    let (ran, deferred_dirty, outstanding_map) = propagate(&network, marked, requested_vec.as_deref(), |mut propagation, mut ready| {
        let mut ran = Vec::new();
        while let Some(next) = ready.pop() {
            let node = next.node().index();
            ran.push(node);
            ready.extend(propagation.finish(next, outcomes[node]));
        }
        let deferred: BTreeSet<usize> = propagation.dirty().map(NodeIndex::index).collect();
        let outstanding: BTreeMap<usize, Outcome> = propagation.outstanding().map(|(node, out)| (node.index(), out)).collect();
        (ran, deferred, outstanding)
    })?;

    let mut downstream = vec![false; count];
    for node in 0..count {
        if dirty[node] || linked.iter().any(|&(source, target)| target == node && downstream[source]) {
            downstream[node] = true;
        }
    }
    let upstream = requested_mask.as_ref().map(|mask| {
        let mut up = mask.clone();
        for node in (0..count).rev() {
            if linked.iter().any(|&(source, target)| source == node && up[target]) {
                up[node] = true;
            }
        }
        up
    });
    let member = Vec::from_fn(count, |node| downstream[node] && upstream.as_ref().is_none_or(|up| up[node]));

    let mut received: Vec<Option<Outcome>> = Vec::with_capacity(count);
    let mut runs = Vec::with_capacity(count);
    for node in 0..count {
        if !member[node] {
            runs.push(false);
            received.push(None);
            continue;
        }
        let inputs = linked.iter().filter(|&&(source, target)| target == node && member[source]).filter_map(|&(source, _)| received[source]);
        let start = dirty[node].then_some(Outcome::Changed);
        let reached = inputs.fold(start, |held, input| Some(held.map_or(input, |held| stronger(held, input))));
        let run = reached == Some(Outcome::Changed);
        runs.push(run);
        received.push(reached.map(|reached| match reached {
            Outcome::Changed => outcomes[node],
            Outcome::Failed | Outcome::Unchanged => reached,
        }));
    }

    let expected_runs: BTreeSet<usize> = (0..count).filter(|&node| runs[node]).collect();
    proptest::prop_assert_eq!(BTreeSet::from_iter(ran.iter().copied()), expected_runs, "exact set of executed nodes");
    proptest::prop_assert_eq!(ran.len(), BTreeSet::from_iter(ran.iter().copied()).len(), "no node executes twice");

    let mut expected_deferred: BTreeSet<usize> = (0..count).filter(|&node| dirty[node] && !member[node]).collect();
    for &(source, target) in &linked {
        if member[source] && !member[target] && received[source] == Some(Outcome::Changed) {
            expected_deferred.insert(target);
        }
    }
    proptest::prop_assert_eq!(deferred_dirty, expected_deferred, "deferred dirty boundary matches reference model");

    let expected_outstanding: BTreeMap<usize, Outcome> = (0..count).filter(|&node| member[node] && received[node] == Some(Outcome::Failed)).map(|node| (node, Outcome::Failed)).collect();
    proptest::prop_assert_eq!(outstanding_map, expected_outstanding, "outstanding failed nodes match reference model");

    let mut below = vec![BTreeSet::<usize>::new(); count];
    for node in (0..count).rev() {
        below[node] = BTreeSet::from_iter(linked.iter().filter(|&&(source, _)| source == node).flat_map(|&(_, target)| iter::once(target).chain(below[target].iter().copied())));
    }
    let position = |node: usize| ran.iter().position(|&item| item == node);
    let ordered = (0..count)
        .flat_map(|above| below[above].iter().map(move |&under| (above, under)))
        .all(|(above, under)| position(above).zip(position(under)).is_none_or(|(above_pos, under_pos)| above_pos <= under_pos));
    proptest::prop_assert!(ordered, "ancestors always execute before descendants");
}
