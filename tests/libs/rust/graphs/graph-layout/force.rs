use approx::assert_abs_diff_eq;
use kurbo::Axis;
use manatee::{FcoseRandomPolicy, FcoseRandomSource, NoopWorkControl};
use petgraph::stable_graph::NodeIndex;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_graph_layout::force;
use rstest::rstest;

use crate::{Failure, Missing, canvas_encloses, encloses, extent, graph};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[property_test(config = proptest::test_runner::Config::with_cases(16))]
fn seeded_force_layout_is_deterministic_and_preserves_graph_geometry(#[strategy = 3_usize..7] count: usize, seed: u64) -> proptest::test_runner::TestCaseResult {
    let mut graph = graph(count)?;
    (2..count).for_each(|index| {
        graph[NodeIndex::new(index)].parent = Some(NodeIndex::new(0));
        graph.add_edge(NodeIndex::new(1), NodeIndex::new(index), ());
    });
    let options = force::Options { random_policy: FcoseRandomPolicy::seeded(FcoseRandomSource::XorShift64Star, seed), .. };
    let label_extent = extent(10.0, 5.0)?;
    let laid = || force::layout(&options, &mut NoopWorkControl, |_, weight| *weight, |_, ()| force::Edge { label: Some(label_extent), .. }, graph.clone());
    let (first, second) = (laid()?, laid()?);
    prop_assert_eq!(first.canvas, second.canvas);
    prop_assert_eq!(first.graph.node_indices().collect::<Vec<_>>(), graph.node_indices().collect::<Vec<_>>());
    prop_assert_eq!(first.graph.edge_indices().collect::<Vec<_>>(), graph.edge_indices().collect::<Vec<_>>());
    first.graph.node_indices().try_for_each(|index| {
        prop_assert_eq!(&first.graph[index], &second.graph[index]);
        graph[index].parent.map_or(Ok(()), |parent| {
            let cluster = &first.graph[parent];
            let child = &first.graph[index];
            let title = cluster.label.ok_or(Failure::Missing(Missing::ClusterTitle))?;
            encloses(cluster.frame, [child.frame, title]);
            prop_assert!(title.y1 <= child.frame.y0 + 1.0e-6, "title {title:?}, child {:?}", child.frame);
            Ok(())
        })
    })?;
    first.graph.edge_indices().try_for_each(|edge| {
        prop_assert_eq!(&first.graph[edge], &second.graph[edge]);
        let label = first.graph[edge].label.ok_or(Failure::Missing(Missing::RequestedForceEdgeLabel))?;
        assert_abs_diff_eq!(label.width(), 10.0, epsilon = 1.0e-7);
        assert_abs_diff_eq!(label.height(), 5.0, epsilon = 1.0e-7);
        Ok(())
    })?;
    canvas_encloses(&first);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn aligned_centers_and_relative_gap_hold(
    #[strategy = proptest::sample::select(vec![Axis::Horizontal, Axis::Vertical])] alignment: Axis,
    #[strategy = 0_u32..=160] gap: u32,
    seed: u64,
) -> proptest::test_runner::TestCaseResult {
    let placement = match alignment {
        Axis::Horizontal => Axis::Vertical,
        Axis::Vertical => Axis::Horizontal,
    };
    let mut graph = graph(3)?;
    let (first, second, third) = (NodeIndex::new(0), NodeIndex::new(1), NodeIndex::new(2));
    graph.add_edge(first, second, ());
    graph.add_edge(second, third, ());
    let options = force::Options {
        random_policy: FcoseRandomPolicy::seeded(FcoseRandomSource::XorShift64Star, seed),
        alignment_constraint: vec![force::Alignment { axis: alignment, members: vec![first, second] }],
        relative_placement_constraint: vec![force::Placement { axis: placement, first: second, second: third, gap: f64::from(gap).try_into()? }],
        ..
    };
    let drawing = force::layout(&options, &mut NoopWorkControl, |_, weight| *weight, |_, ()| force::Edge { .. }, graph)?;
    let [one, two, three] = [first, second, third].map(|index| drawing.graph[index].frame.center());
    let component = |axis, center: kurbo::Point| match axis {
        Axis::Horizontal => center.x,
        Axis::Vertical => center.y,
    };
    assert_abs_diff_eq!(component(placement, one), component(placement, two), epsilon = 1.0e-7);
    prop_assert!(component(placement, three) - component(placement, two) >= f64::from(gap) - 1.0e-7, "placement gap {gap}: {two:?} -> {three:?}");
    canvas_encloses(&drawing);
    Ok(())
}

#[rstest]
#[case::width_only(40.0, 0.0)]
#[case::height_only(0.0, 14.0)]
fn degenerate_title_preserves_nonzero_dimension(#[case] width: f64, #[case] height: f64) -> Result<(), Failure> {
    let mut graph = graph(3)?;
    let (cluster, child, exterior) = (NodeIndex::new(0), NodeIndex::new(1), NodeIndex::new(2));
    graph[cluster].extent = extent(width, height)?;
    graph[child].parent = Some(cluster);
    graph.add_edge(child, exterior, ());
    let drawing = force::layout(&force::Options { .. }, &mut NoopWorkControl, |_, weight| *weight, |_, ()| force::Edge { .. }, graph)?;
    let title = drawing.graph[cluster].label.ok_or(Failure::Missing(Missing::NonemptyTitleExtent))?;
    assert_abs_diff_eq!(title.width(), width, epsilon = 1.0e-7);
    assert_abs_diff_eq!(title.height(), height, epsilon = 1.0e-7);
    encloses(drawing.graph[cluster].frame, [title]);
    assert!(title.y1 <= drawing.graph[child].frame.y0 + 1.0e-7, "title is above child");
    Ok(())
}
