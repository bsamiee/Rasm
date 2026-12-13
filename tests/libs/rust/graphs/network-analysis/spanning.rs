use std::collections::BTreeSet;

use petgraph::Undirected;
use petgraph::graph::{EdgeIndex, NodeIndex};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_network_analysis::{NetworkError, steiner, tree};
use rstest::rstest;
use typed_floats::tf64::PositiveFinite;

use crate::{component_mask, graph};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sum(edges: &[(usize, usize, u16)], chosen: usize) -> u32 { edges.iter().enumerate().filter(|&(index, _)| chosen & (1 << index) != 0).map(|(_, &(_, _, weight))| u32::from(weight)).sum() }

fn mask(edges: &BTreeSet<EdgeIndex>) -> usize { edges.iter().map(|edge| 1 << edge.index()).sum() }

#[property_test]
fn minimum_spanning_forest_matches_exhaustive_connected_subsets(#[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, 0_u16..11), 0..10)] edges: Vec<(usize, usize, u16)>) {
    let network = graph::<_, Undirected>(5, &edges);
    let all = (1 << edges.len()) - 1;
    let partition = |chosen| (0..5).map(|node| component_mask(&edges, 5, chosen, node, None)).collect::<BTreeSet<_>>();
    let full = partition(all);
    let required = u32::try_from(5 - full.len())?;
    let eligible = |chosen: usize| chosen.count_ones() == required && partition(chosen) == full;
    let optimal = (0..=all).filter(|&chosen| eligible(chosen)).map(|chosen| sum(&edges, chosen)).min().ok_or_else(|| TestCaseError::fail("missing spanning forest"))?;
    let chosen = mask(&tree(&network, |edge| *edge.weight()));
    prop_assert!(eligible(chosen), "forest mask {} does not span all components without cycles", chosen);
    prop_assert_eq!(sum(&edges, chosen), optimal);
}

#[property_test]
fn steiner_tree_is_connected_and_within_two_of_exhaustive_optimum(
    #[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, 1_u16..11), 0..10)] edges: Vec<(usize, usize, u16)>,
    #[strategy = 1_usize..32] terminals: usize,
) {
    let network = graph::<_, Undirected>(5, &edges);
    let start = usize::try_from(terminals.trailing_zeros())?;
    let connected = |chosen| component_mask(&edges, 5, chosen, start, None) & terminals == terminals;
    let all = (1 << edges.len()) - 1;
    let optimal = (0..=all).filter(|&chosen| connected(chosen)).map(|chosen| sum(&edges, chosen)).min();
    let result = steiner(&network, (0..5).filter(|node| terminals & (1 << node) != 0).map(NodeIndex::new), |edge| PositiveFinite::from(*edge.weight()))?;
    match (result, optimal) {
        (None, None) => (),
        (Some(returned), Some(optimum)) => {
            let chosen = mask(&returned);
            prop_assert!(connected(chosen), "selected edges {} fail to connect terminals {}", chosen, terminals);
            let weight = sum(&edges, chosen);
            let ceiling = match (terminals.count_ones(), terminals) {
                (0..=2, _) | (_, 31) => optimum,
                (_, _) => 2 * optimum,
            };
            prop_assert!((optimum..=ceiling).contains(&weight), "Steiner weight {} outside [{}, {}], exact for two-terminal shortest paths and all-terminal MSTs", weight, optimum, ceiling);
        }
        (actual, expected) => prop_assert_eq!(actual.map(|returned| sum(&edges, mask(&returned))), expected),
    }
}

#[rstest]
#[case::no_terminals(&[], Some([].as_slice()))]
#[case::single_terminal(&[2], Some([].as_slice()))]
#[case::duplicate_terminals(&[0, 0, 1], Some([0].as_slice()))]
#[case::disconnected_terminals(&[0, 2], None)]
fn steiner_handles_terminal_set_boundaries(#[case] terminals: &[usize], #[case] expected: Option<&[usize]>) -> Result<(), NetworkError<NodeIndex, EdgeIndex>> {
    let network = graph::<_, Undirected>(3, &[(0, 1, 2_u16)]);
    let result = steiner(&network, terminals.iter().copied().map(NodeIndex::new), |edge| PositiveFinite::from(*edge.weight()))?;
    assert_eq!(result, expected.map(|edges| edges.iter().copied().map(EdgeIndex::new).collect()));
    Ok(())
}
