use core::assert_matches;
use std::collections::BTreeSet;

use kurbo::{Axis, Point};
use nonempty_collections::NEBTreeMap;
use petgraph::stable_graph::NodeIndex;
use rasm_graphs::layout::{DrawingError, Refusal, force, layered};
use rstest::rstest;

use super::{Failure, graph};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn invalid_force_inputs_accumulate_missing_starts_constraints_and_cluster_constraints() -> Result<(), Failure> {
    let mut graph = graph(3, [])?;
    let cluster = NodeIndex::new(0);
    graph[NodeIndex::new(1)].parent = Some(cluster);
    graph[NodeIndex::new(2)].parent = Some(NodeIndex::new(6));
    let options = force::Options {
        start: force::Start::Centers(NEBTreeMap::new(NodeIndex::new(5), Point::ORIGIN)),
        alignment_constraint: vec![force::Alignment { axis: Axis::Horizontal, members: vec![cluster, NodeIndex::new(7)] }],
        relative_placement_constraint: vec![force::Placement { axis: Axis::Vertical, first: cluster, second: NodeIndex::new(4), gap: 20.0.try_into()? }],
        ..
    };
    let result = force::layout(&options, &mut manatee::NoopWorkControl, |_, weight| *weight, |_, ()| force::Edge { .. }, graph);
    let expected = BTreeSet::from([
        (NodeIndex::new(0), Refusal::Constrained),
        (NodeIndex::new(4), Refusal::Missing),
        (NodeIndex::new(5), Refusal::Missing),
        (NodeIndex::new(6), Refusal::Missing),
        (NodeIndex::new(7), Refusal::Missing),
    ]);
    assert_matches!(result, Err(DrawingError::Refused { refusals }) if refusals.iter().copied().collect::<BTreeSet<_>>() == expected);
    Ok(())
}

#[rstest]
#[case::missing_parent(&[(0, 8)], &[(8, Refusal::Missing)])]
#[case::self_parent(&[(0, 0)], &[(0, Refusal::Nesting)])]
#[case::cycle(&[(0, 1), (1, 2), (2, 0)], &[(0, Refusal::Nesting), (1, Refusal::Nesting), (2, Refusal::Nesting)])]
#[case::accumulated(&[(0, 1), (1, 0), (2, 9)], &[(0, Refusal::Nesting), (1, Refusal::Nesting), (9, Refusal::Missing)])]
fn invalid_parent_hierarchy_refuses_all_offending_nodes(#[case] parents: &[(usize, usize)], #[case] expected: &[(usize, Refusal)]) -> Result<(), Failure> {
    let mut graph = graph(3, [])?;
    parents.iter().for_each(|&(child, parent)| graph[NodeIndex::new(child)].parent = Some(NodeIndex::new(parent)));
    let result = layered::layout(&layered::Options { .. }, &mut dugong::NoopWorkControl, |_, weight| *weight, |_, ()| layered::Edge { .. }, graph);
    let expected = expected.iter().map(|&(index, refusal)| (NodeIndex::new(index), refusal)).collect::<BTreeSet<_>>();
    assert_matches!(result, Err(DrawingError::Refused { refusals }) if refusals.iter().copied().collect::<BTreeSet<_>>() == expected);
    Ok(())
}
