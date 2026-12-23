use core::{assert_matches, iter};
use std::collections::{BTreeMap, BTreeSet};

use nonempty_collections::NEBTreeSet;
use petgraph::Direction;
use petgraph::stable_graph::NodeIndex;
use petgraph::visit::{Dfs, IntoNodeReferences as _, Reversed, Walker as _};
use proptest::property_test;
use rasm_graphs::dependencies::invalidation::{Outcome, Propagation, Ready, propagate, reach, reachable};
use rasm_graphs::dependencies::{DependencyError, Refusal, evaluation};

use super::forward_pairs;
use crate::{Failure, from_parts};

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

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn reach_slices_forward_and_backward_subgraphs_and_refuses_missing_nodes() -> Result<(), Failure> {
    let graph = from_parts(["root", "left", "right", "leaf", "isolated"], [(0, 1, ()), (0, 2, ()), (1, 3, ())]);
    let [root, left, _, leaf, isolated] = [0, 1, 2, 3, 4].map(NodeIndex::new);
    let network = evaluation(graph)?;
    let forward = reach(&network, [left], Direction::Outgoing)?;
    assert_eq!(forward.node_weights().copied().copied().collect::<BTreeSet<_>>(), BTreeSet::from(["left", "leaf"]), "forward reach from left");
    let backward = reachable(&network, [leaf], Direction::Incoming)?;
    assert_eq!((&backward).node_references().map(|(id, &name)| (id, name)).collect::<BTreeMap<_, _>>(), BTreeMap::from([(root, "root"), (left, "left"), (leaf, "leaf")]), "backward reach from leaf");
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
    let linked = forward_pairs(count).zip(edges).filter_map(|(pair, linked)| linked.then_some(pair));
    let network = evaluation(from_parts(iter::repeat_n((), count), linked.map(|(source, target)| (source, target, ()))))?;
    let graph = network.inner();
    let flags = |mask: &[bool]| graph.node_indices().zip(mask.iter().copied()).filter_map(|(node, marked)| marked.then_some(node)).collect::<Vec<_>>();
    let marked = flags(&dirty);
    let requested = requested_mask.as_deref().map(flags);
    let (ran, deferred_dirty, outstanding_map) = propagate(&network, marked.iter().copied(), requested.as_deref(), |propagation, ready| settled(propagation, ready, &outcomes))?;

    let incoming = |node| graph.neighbors_directed(node, Direction::Incoming);
    let downstream = marked.into_iter().flat_map(|seed| Dfs::new(graph, seed).iter(graph)).collect::<BTreeSet<_>>();
    let upstream = requested.map(|seeds| {
        let reversed = Reversed(graph);
        seeds.into_iter().flat_map(|seed| Dfs::new(reversed, seed).iter(reversed)).collect::<BTreeSet<_>>()
    });
    let member = |node: NodeIndex| downstream.contains(&node) && upstream.as_ref().is_none_or(|up| up.contains(&node));

    let mut expected_runs = BTreeSet::new();
    let mut received = vec![None; count];
    graph.node_indices().filter(|&node| member(node)).for_each(|node| {
        let input = incoming(node).filter_map(|source| received[source.index()]);
        let input = input.chain(dirty[node.index()].then_some(Outcome::Changed)).max_by_key(|outcome| match outcome {
            Outcome::Unchanged => 0,
            Outcome::Changed => 1,
            Outcome::Failed => 2,
        });
        received[node.index()] = input.map(|outcome| match outcome {
            Outcome::Changed => {
                expected_runs.insert(node.index());
                outcomes[node.index()]
            }
            Outcome::Failed | Outcome::Unchanged => outcome,
        });
    });

    let positions = ran.iter().copied().zip(0..).collect::<BTreeMap<_, _>>();
    proptest::prop_assert_eq!(positions.keys().copied().collect::<BTreeSet<_>>(), expected_runs, "exact set of executed nodes");
    proptest::prop_assert_eq!(ran.len(), positions.len(), "no node executes twice");

    let expected_deferred = graph
        .node_indices()
        .filter(|node| dirty[node.index()])
        .chain(graph.node_indices().filter(|node| received[node.index()] == Some(Outcome::Changed)).flat_map(|node| graph.neighbors(node)))
        .filter(|&node| !member(node))
        .map(NodeIndex::index)
        .collect::<BTreeSet<_>>();
    proptest::prop_assert_eq!(deferred_dirty, expected_deferred, "deferred dirty boundary matches reference model");

    let expected_outstanding = received.into_iter().enumerate().filter_map(|(node, outcome)| (outcome == Some(Outcome::Failed)).then_some((node, Outcome::Failed))).collect::<BTreeMap<_, _>>();
    proptest::prop_assert_eq!(outstanding_map, expected_outstanding, "outstanding failed nodes match reference model");

    let ordered = positions.iter().all(|(&ancestor, position)| Dfs::new(graph, NodeIndex::new(ancestor)).iter(graph).filter_map(|node| positions.get(&node.index())).all(|later| position <= later));
    proptest::prop_assert!(ordered, "ancestors always execute before descendants");
}
