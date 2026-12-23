use std::collections::BTreeSet;

use petgraph::Undirected;
use petgraph::algo::connected_components;
use petgraph::graph::{EdgeIndex, NodeIndex};
use petgraph::visit::{Dfs, EdgeFiltered, EdgeRef as _, Walker as _};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_graphs::networks::NetworkError;
use rasm_graphs::networks::spanning::{steiner, tree};
use rstest::rstest;
use typed_floats::tf64::PositiveFinite;

use super::graph;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn mask(edges: BTreeSet<EdgeIndex>) -> usize { edges.into_iter().fold(0, |selected, edge| selected | (1 << edge.index())) }

fn sum(edges: &[(usize, usize, u16)], chosen: usize) -> u32 { edges.iter().enumerate().filter(|&(index, _)| chosen & (1 << index) != 0).map(|(_, &(_, _, weight))| u32::from(weight)).sum() }

// --- [TESTS] ---------------------------------------------------------------------------

#[property_test]
fn minimum_spanning_forest_matches_exhaustive_connected_subsets(#[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, 0_u16..11), 0..10)] edges: Vec<(usize, usize, u16)>) {
    let network = graph::<_, Undirected>(5, edges.iter().copied());
    let components = connected_components(&network);
    let required = u32::try_from(network.node_count() - components)?;
    let eligible = |chosen: usize| chosen.count_ones() == required && connected_components(&EdgeFiltered::from_fn(&network, |edge| chosen & (1 << edge.id().index()) != 0)) == components;
    let optimal = (0..(1 << network.edge_count())).filter(|&chosen| eligible(chosen)).map(|chosen| sum(&edges, chosen)).min().ok_or_else(|| TestCaseError::fail("missing spanning forest"))?;
    let chosen = mask(tree(&network, |edge| *edge.weight()));
    prop_assert!(eligible(chosen), "forest mask {} does not span all components without cycles", chosen);
    prop_assert_eq!(sum(&edges, chosen), optimal);
}

#[rstest]
#[case::no_terminals(&[], Some([].as_slice()))]
#[case::single_terminal(&[2], Some([].as_slice()))]
#[case::duplicate_terminals(&[0, 0, 1], Some([0].as_slice()))]
#[case::disconnected_terminals(&[0, 2], None)]
fn steiner_handles_terminal_set_boundaries(#[case] terminals: &[usize], #[case] expected: Option<&[usize]>) -> Result<(), NetworkError<NodeIndex, EdgeIndex>> {
    let network = graph::<_, Undirected>(3, [(0, 1, 2_u16)]);
    let result = steiner(&network, terminals.iter().copied().map(NodeIndex::new), |edge| PositiveFinite::from(*edge.weight()))?;
    assert_eq!(result, expected.map(|edges| edges.iter().copied().map(EdgeIndex::new).collect()));
    Ok(())
}

#[property_test]
fn steiner_tree_is_connected_and_within_two_of_exhaustive_optimum(
    #[strategy = proptest::collection::vec((0_usize..5, 0_usize..5, 1_u16..11), 0..10)] edges: Vec<(usize, usize, u16)>,
    #[strategy = 1_usize..32] terminals: usize,
) {
    let network = graph::<_, Undirected>(5, edges.iter().copied());
    let start = NodeIndex::new(usize::try_from(terminals.trailing_zeros())?);
    let connected = |chosen: usize| {
        let candidate = EdgeFiltered::from_fn(&network, |edge| chosen & (1 << edge.id().index()) != 0);
        let visited = Dfs::new(&candidate, start).iter(&candidate).map(|node| 1 << node.index()).sum::<usize>();
        visited & terminals == terminals
    };
    let optimal = (0..(1 << network.edge_count())).filter(|&chosen| connected(chosen)).map(|chosen| sum(&edges, chosen)).min();
    let result = steiner(&network, network.node_indices().filter(|node| terminals & (1 << node.index()) != 0), |edge| PositiveFinite::from(*edge.weight()))?;
    match (result, optimal) {
        (None, None) => (),
        (Some(returned), Some(optimum)) => {
            let chosen = mask(returned);
            prop_assert!(connected(chosen), "selected edges {} fail to connect terminals {}", chosen, terminals);
            let weight = sum(&edges, chosen);
            let ceiling = match (terminals.count_ones(), terminals) {
                (0..=2, _) => optimum,
                (_, mask) if mask == (1 << network.node_count()) - 1 => optimum,
                (..) => 2 * optimum,
            };
            prop_assert!((optimum..=ceiling).contains(&weight), "Steiner weight {} outside [{}, {}], exact for two-terminal shortest paths and all-terminal MSTs", weight, optimum, ceiling);
        }
        (actual, expected) => prop_assert_eq!(actual.map(|returned| sum(&edges, mask(returned))), expected),
    }
}
