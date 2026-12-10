use std::collections::BTreeSet;

use petgraph::graph::{EdgeIndex, NodeIndex};
use petgraph::{Directed, Undirected};
use proptest::strategy::Just;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test as proptest};
use rasm_network_analysis::{Connectedness, biconnected, components, min_cut};
use rstest::rstest;
use typed_floats::tf64::PositiveFinite;

use crate::{component_mask, graph};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn weak_and_strong_components_distinguish_one_way_connections_and_isolates() {
    let network = graph::<_, Directed>(6, &[(0, 1, ()), (1, 0, ()), (1, 2, ()), (2, 3, ()), (3, 2, ()), (4, 4, ())]);
    let partitions = |connectedness| components(&network, connectedness).into_iter().map(|members| members.into_iter().map(NodeIndex::index).collect::<BTreeSet<_>>()).collect::<BTreeSet<_>>();
    assert_eq!(partitions(Connectedness::Weak), BTreeSet::from([BTreeSet::from([0, 1, 2, 3]), BTreeSet::from([4]), BTreeSet::from([5])]));
    assert_eq!(partitions(Connectedness::Strong), BTreeSet::from([BTreeSet::from([0, 1]), BTreeSet::from([2, 3]), BTreeSet::from([4]), BTreeSet::from([5])]));
}

#[test]
fn parallel_arcs_share_a_block_without_being_bridges() {
    let network = graph::<_, Undirected>(4, &[(0, 1, ()), (0, 1, ()), (1, 2, ()), (2, 2, ())]);
    let actual = biconnected(&network);
    assert_eq!(actual.articulation_points, BTreeSet::from([NodeIndex::new(1)]));
    assert_eq!(actual.bridges, BTreeSet::from([EdgeIndex::new(2)]));
    assert_eq!(actual.blocks.into_iter().collect::<BTreeSet<_>>(), BTreeSet::from([BTreeSet::from([EdgeIndex::new(0), EdgeIndex::new(1)]), BTreeSet::from([EdgeIndex::new(2)])]));
}

#[proptest]
fn articulation_and_bridge_sets_match_connectivity_after_deletion(#[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, Just(1_u16)), 0..12)] edges: Vec<(usize, usize, u16)>) {
    let network = graph::<_, Undirected>(5, &edges);
    let all = (1 << edges.len()) - 1;
    let count = |chosen, excluded| (0..5).filter(|&node| excluded != Some(node)).map(|node| component_mask(&edges, 5, chosen, node, excluded)).collect::<BTreeSet<_>>().len();
    let original = count(all, None);
    let cuts = biconnected(&network);
    prop_assert_eq!(cuts.articulation_points, (0..5).filter(|&node| count(all, Some(node)) > original).map(NodeIndex::new).collect::<BTreeSet<_>>());
    prop_assert_eq!(cuts.bridges, (0..edges.len()).filter(|&index| count(all & !(1 << index), None) > original).map(EdgeIndex::new).collect::<BTreeSet<_>>());
}

#[rstest]
#[case::empty(0)]
#[case::singleton(1)]
fn global_cut_of_fewer_than_two_nodes_is_absent(#[case] count: usize) {
    let network = graph::<u16, Undirected>(count, &[]);
    assert_eq!(min_cut(&network, |edge| PositiveFinite::from(*edge.weight())), None);
}

#[proptest]
fn global_cut_matches_exhaustive_bipartitions(#[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, 0_u16..11), 0..12)] edges: Vec<(usize, usize, u16)>) {
    let network = graph::<_, Undirected>(5, &edges);
    let capacity = |side: usize| edges.iter().filter(|&&(left, right, _)| (side & (1 << left) != 0) != (side & (1 << right) != 0)).map(|&(_, _, weight)| u32::from(weight)).sum::<u32>();
    let expected = (1..31).map(capacity).min().ok_or_else(|| TestCaseError::fail("missing bipartition"))?;
    let cut = min_cut(&network, |edge| PositiveFinite::from(*edge.weight())).ok_or_else(|| TestCaseError::fail("missing cut"))?;
    let side = cut.side.iter().map(|node| 1 << node.index()).sum::<usize>();
    prop_assert!((1..31).contains(&side), "nontrivial bipartition mask {}", side);
    let crossings = edges.iter().enumerate().filter(|&(_, &(left, right, _))| (side & (1 << left) != 0) != (side & (1 << right) != 0)).map(|(index, _)| EdgeIndex::new(index)).collect::<BTreeSet<_>>();
    prop_assert_eq!(cut.edges, crossings);
    prop_assert_eq!(capacity(side), expected);
    prop_assert_eq!(cut.value.to_bits(), f64::from(expected).to_bits());
}
