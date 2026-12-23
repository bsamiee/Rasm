use core::panic::Location;
use core::{assert_matches, iter};
use std::collections::BTreeSet;

use itertools::Itertools as _;
use petgraph::algo::tarjan_scc;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _};
use proptest::prelude::Just;
use proptest::property_test;
use rasm_graphs::dependencies::{DependencyError, cycles, evaluation};
use rstest::rstest;

use crate::{Failure, from_parts};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn brute_force_simple_cycles(graph: &StableDiGraph<(), ()>) -> BTreeSet<Vec<usize>> {
    graph
        .node_indices()
        .flat_map(|start| {
            let later = graph.node_indices().filter(move |&node| node > start);
            (0..graph.node_count()).flat_map(move |length| later.clone().permutations(length).map(move |path| (start, path)))
        })
        .filter_map(|(start, path)| {
            let cycle = iter::once(start).chain(path.iter().copied());
            let closed = cycle.clone().zip(cycle.clone().skip(1).chain([start])).all(|(source, target)| graph.contains_edge(source, target));
            closed.then(|| cycle.map(NodeIndex::index).collect())
        })
        .collect()
}

fn canonical_cycle(cycle: &[NodeIndex]) -> Vec<usize> { cycle.iter().position_min().map_or_else(Vec::new, |start| iter::chain(&cycle[start..], &cycle[..start]).map(|node| node.index()).collect()) }

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::self_loop(1, &[(0, 0)], vec![vec![0]])]
#[case::three_cycle(3, &[(0, 1), (1, 2), (2, 0)], vec![vec![0, 1, 2]])]
#[case::two_disjoint_cyclic_sccs(5, &[(0, 1), (1, 0), (2, 3), (3, 4), (4, 2)], vec![vec![0, 1], vec![2, 3, 4]])]
fn evaluation_refuses_every_cyclic_component_with_closed_paths(#[case] count: usize, #[case] edges: &[(usize, usize)], #[case] expected: Vec<Vec<usize>>) -> Result<(), Failure> {
    let graph: StableDiGraph<(), ()> = from_parts(iter::repeat_n((), count), edges.iter().map(|&(source, target)| (source, target, ())));
    let paths = match evaluation(graph) {
        Err(DependencyError::Cycle { paths }) => Ok(paths),
        Ok(_) | Err(DependencyError::Refused { .. }) => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(paths.len().get(), expected.len(), "one reported cycle per cyclic SCC");
    let closed = paths.into_iter().map(|cycle| cycle.left().ok_or(Failure::Missing(Location::caller()))).collect::<Result<Vec<_>, _>>()?;
    let absent = closed.iter().flat_map(|cycle| cycle.iter().circular_array_windows()).filter(|&[&source, &target]| !edges.contains(&(source.index(), target.index()))).collect::<Vec<_>>();
    assert_matches!(absent.as_slice(), [], "every reported cycle closes along graph edges");
    let reported = closed.iter().map(|cycle| cycle.iter().map(|node| node.index()).collect::<BTreeSet<_>>()).collect::<BTreeSet<_>>();
    let expected = expected.into_iter().map(BTreeSet::from_iter).collect::<BTreeSet<_>>();
    assert_eq!(reported, expected, "every distinct cyclic component is reported");
    Ok(())
}

#[property_test]
fn simple_cycles_match_brute_force_enumeration(
    #[strategy = (1_usize..=5).prop_flat_map(|count| (Just(count), proptest::collection::vec(proptest::bool::weighted(0.35), count * count)))] (count, adj): (usize, Vec<bool>),
) {
    let arcs = (0..count).cartesian_product(0..count).zip(adj).filter_map(|((source, target), linked)| linked.then_some((source, target, ())));
    let graph = from_parts(iter::repeat_n((), count), arcs);
    let found = cycles::simple(&graph).map(|cycle| canonical_cycle(&cycle)).sorted().collect_vec();
    let expected = brute_force_simple_cycles(&graph).into_iter().collect::<Vec<_>>();
    proptest::prop_assert_eq!(found, expected, "Johnson simple cycles match brute-force oracle");
}

#[test]
fn condensed_collapses_sccs_into_acyclic_components_and_retains_cross_edges() {
    let graph: StableDiGraph<(), u32> = from_parts([(); 4], [(0, 1, 1), (1, 0, 2), (1, 2, 3), (2, 3, 4), (3, 2, 5)]);
    let [first, second, third, fourth] = [0, 1, 2, 3].map(NodeIndex::new);
    let dag = cycles::condensed(&graph);
    let members = |component: NodeIndex| dag[component].iter().copied().collect::<BTreeSet<_>>();
    let partition = dag.node_indices().map(members).collect::<BTreeSet<_>>();
    let first_pair = BTreeSet::from([first, second]);
    let second_pair = BTreeSet::from([third, fourth]);
    assert_eq!(partition, BTreeSet::from([first_pair.clone(), second_pair.clone()]), "precise strongly connected components");
    assert_eq!(
        dag.edge_references().map(|edge| (members(edge.source()), members(edge.target()), *edge.weight())).collect::<Vec<_>>(),
        vec![(first_pair, second_pair, petgraph::stable_graph::EdgeIndex::new(2))],
        "the cross edge retains its endpoints' components and ID",
    );
}

#[test]
fn tear_prefers_keeping_high_cost_edges_over_low_cost_edges() {
    let graph: StableDiGraph<(), u32> = from_parts([(); 3], [(0, 1, 100), (1, 2, 50), (2, 0, 10)]);
    let torn = cycles::tear(graph, |&cost| cost);
    assert_eq!(torn.evaluation.edge_count(), 2, "two highest-cost edges kept");
    let torn_weights: Vec<u32> = torn.blocks.iter().flat_map(|block| block.torn.iter().map(|&(_, _, weight)| weight)).collect();
    assert_eq!(torn_weights, vec![10], "lowest-cost feedback edge torn");
}

#[property_test]
fn tear_preserves_edges_and_partitions_nodes_by_original_scc(
    #[strategy = (1_usize..=7).prop_flat_map(|count| (Just(count), proptest::collection::vec(proptest::option::weighted(0.3, 1_u32..100), count * count)))] (count, weights): (usize, Vec<Option<u32>>),
) {
    let arcs = (0..count).cartesian_product(0..count).zip(weights).filter_map(|((source, target), weight)| weight.map(|weight| (source, target, weight)));
    let graph: StableDiGraph<(), u32> = from_parts(iter::repeat_n((), count), arcs);
    let stored = graph.edge_references().map(|edge| (edge.source(), edge.target(), *edge.weight())).sorted().collect_vec();
    let expected = tarjan_scc(&graph).into_iter().map(BTreeSet::from_iter).collect::<BTreeSet<_>>();
    let torn = cycles::tear(graph, |&cost| cost);
    let partitioned = torn.blocks.iter().map(|block| block.members.iter().copied().collect::<BTreeSet<_>>()).collect::<BTreeSet<_>>();
    proptest::prop_assert_eq!(torn.blocks.len(), expected.len(), "one block per SCC");
    proptest::prop_assert_eq!(partitioned, expected, "blocks equal mutual-reachability components");
    let restored =
        torn.evaluation.edge_references().map(|edge| (edge.source(), edge.target(), *edge.weight())).chain(torn.blocks.iter().flat_map(|block| block.torn.iter().copied())).sorted().collect_vec();
    proptest::prop_assert_eq!(restored, stored, "every weighted edge is either kept or torn");
    torn.blocks.iter().try_for_each(|block| {
        let members: BTreeSet<NodeIndex> = block.members.iter().copied().collect();
        block.torn.iter().try_for_each(|&(source, target, _)| {
            proptest::prop_assert!(members.contains(&source) && members.contains(&target), "every torn edge lies inside its SCC block");
            Ok(())
        })
    })?;
}
