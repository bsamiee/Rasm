use core::{assert_matches, iter};
use std::collections::{BTreeMap, BTreeSet};

use nonempty_collections::NEBTreeSet;
use petgraph::Direction;
use petgraph::data::{Element, FromElements as _};
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use proptest::property_test;
use rasm_dependency_graph::{DependencyError, Outcome, Propagation, Ready, Refusal, evaluation, propagate, reach};

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn settled<'id, N, E>(mut propagation: Propagation<'_, 'id, N, E>, mut ready: Vec<Ready<'id>>, outcomes: &[Outcome]) -> (Vec<usize>, BTreeSet<usize>, BTreeMap<usize, Outcome>) {
    let ran = iter::from_fn(|| {
        ready.pop().map(|next| {
            let node = next.node.index();
            ready.extend(propagation.finish(next, outcomes[node]));
            node
        })
    })
    .collect();
    (ran, propagation.dirty().map(NodeIndex::index).collect(), propagation.outstanding().map(|(node, outcome)| (node.index(), outcome)).collect())
}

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
    let graph = StableDiGraph::<(), ()>::from_elements(iter::repeat_n(Element::Node { weight: () }, count).chain(linked.iter().map(|&(source, target)| Element::Edge { source, target, weight: () })));
    let network = evaluation(graph)?;
    let marked = Vec::from_iter(dirty.iter().enumerate().filter(|(_, flag)| **flag).map(|(node, _)| NodeIndex::new(node)));
    let requested = requested_mask.as_ref().map(|mask| Vec::from_iter(mask.iter().enumerate().filter(|(_, flag)| **flag).map(|(node, _)| NodeIndex::new(node))));
    let (ran, deferred_dirty, outstanding_map) = propagate(&network, marked, requested.as_deref(), |propagation, ready| settled(propagation, ready, &outcomes))?;

    let downstream = (0..count).fold(Vec::with_capacity(count), |mut downstream: Vec<bool>, node| {
        let reached = dirty[node] || linked.iter().any(|&(source, target)| target == node && downstream[source]);
        downstream.push(reached);
        downstream
    });
    let upstream = requested_mask.as_ref().map(|mask| {
        (0..count).rev().fold(Vec::with_capacity(count), |mut later: Vec<bool>, node| {
            let reached = mask[node] || linked.iter().any(|&(source, target)| source == node && later[count - 1 - target]);
            later.push(reached);
            later
        })
    });
    let member = Vec::from_fn(count, |node| downstream[node] && upstream.as_ref().is_none_or(|up| up[count - 1 - node]));

    let (runs, received): (Vec<bool>, Vec<Option<Outcome>>) = (0..count)
        .fold(Vec::with_capacity(count), |mut settled: Vec<(bool, Option<Outcome>)>, node| {
            let reached = member[node]
                .then(|| {
                    linked
                        .iter()
                        .filter(|&&(source, target)| target == node && member[source])
                        .filter_map(|&(source, _)| settled[source].1)
                        .fold(dirty[node].then_some(Outcome::Changed), |held, input| Some(held.map_or(input, |held| stronger(held, input))))
                })
                .flatten();
            let entry = (
                reached == Some(Outcome::Changed),
                reached.map(|reached| match reached {
                    Outcome::Changed => outcomes[node],
                    Outcome::Failed | Outcome::Unchanged => reached,
                }),
            );
            settled.push(entry);
            settled
        })
        .into_iter()
        .unzip();

    let expected_runs: BTreeSet<usize> = (0..count).filter(|&node| runs[node]).collect();
    proptest::prop_assert_eq!(BTreeSet::from_iter(ran.iter().copied()), expected_runs, "exact set of executed nodes");
    proptest::prop_assert_eq!(ran.len(), BTreeSet::from_iter(ran.iter().copied()).len(), "no node executes twice");

    let expected_deferred: BTreeSet<usize> = (0..count)
        .filter(|&node| dirty[node] && !member[node])
        .chain(linked.iter().filter(|&&(source, target)| member[source] && !member[target] && received[source] == Some(Outcome::Changed)).map(|&(_, target)| target))
        .collect();
    proptest::prop_assert_eq!(deferred_dirty, expected_deferred, "deferred dirty boundary matches reference model");

    let expected_outstanding: BTreeMap<usize, Outcome> = (0..count).filter(|&node| member[node] && received[node] == Some(Outcome::Failed)).map(|node| (node, Outcome::Failed)).collect();
    proptest::prop_assert_eq!(outstanding_map, expected_outstanding, "outstanding failed nodes match reference model");

    let below = (0..count).rev().fold(Vec::new(), |later: Vec<BTreeSet<usize>>, node| {
        let reached = BTreeSet::from_iter(linked.iter().filter(|&&(source, _)| source == node).flat_map(|&(_, target)| iter::once(target).chain(later[target - node - 1].iter().copied())));
        iter::chain([reached], later).collect()
    });
    let position = |node: usize| ran.iter().position(|&item| item == node);
    let ordered = (0..count)
        .flat_map(|above| below[above].iter().map(move |&under| (above, under)))
        .all(|(above, under)| position(above).zip(position(under)).is_none_or(|(above_pos, under_pos)| above_pos <= under_pos));
    proptest::prop_assert!(ordered, "ancestors always execute before descendants");
}
