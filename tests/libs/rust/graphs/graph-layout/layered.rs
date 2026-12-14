use core::iter;

use approx::assert_abs_diff_eq;
use dugong::{NoopWorkControl, RankDir};
use kurbo::Size;
use petgraph::stable_graph::NodeIndex;
use proptest::arbitrary::any;
use proptest::strategy::Just;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_graph_layout::{Drawing, Interpolation, Node, layered};
use rstest::rstest;

use crate::{Failure, Missing, canvas_encloses, encloses, endpoints, extent, graph, node};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn dag_ranks_follow_every_arc_in_each_direction(
    #[strategy = (2_usize..7).prop_flat_map(|count| (Just(count), proptest::collection::vec(any::<bool>(), count * count)))] input: (usize, Vec<bool>),
    #[strategy = proptest::sample::select(vec![RankDir::TB, RankDir::BT, RankDir::LR, RankDir::RL])] direction: RankDir,
) -> proptest::test_runner::TestCaseResult {
    let (count, adjacency) = input;
    let mut graph = graph(count)?;
    (0..count - 1)
        .flat_map(|source| (source + 1..count).map(move |target| (source, target)))
        .filter(|&(source, target)| (source == 0 && target == count - 1) || adjacency[source * count + target])
        .for_each(|(source, target)| _ = graph.add_edge(NodeIndex::new(source), NodeIndex::new(target), ()));
    let drawing = layered::layout(&layered::Options { rankdir: Some(direction), .. }, &mut NoopWorkControl, |_, weight| *weight, |_, ()| layered::Edge { .. }, graph.clone())?;
    prop_assert_eq!(drawing.graph.node_indices().collect::<Vec<_>>(), graph.node_indices().collect::<Vec<_>>());
    prop_assert_eq!(drawing.graph.edge_indices().collect::<Vec<_>>(), graph.edge_indices().collect::<Vec<_>>());
    graph.edge_indices().try_for_each(|index| {
        let (source, target) = graph.edge_endpoints(index).ok_or(Failure::Missing(Missing::DagArc))?;
        let (left, right) = (drawing.graph[source].frame, drawing.graph[target].frame);
        prop_assert!(
            match direction {
                RankDir::TB => left.y1 < right.y0,
                RankDir::BT => right.y1 < left.y0,
                RankDir::LR => left.x1 < right.x0,
                RankDir::RL => right.x1 < left.x0,
            },
            "{direction:?}: source {left:?}, target {right:?}"
        );
        Ok(())
    })?;
    canvas_encloses(&drawing);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(24))]
fn nested_clusters_enclose_children_titles_and_canvas(
    #[strategy = 1_usize..5] count: usize,
    #[strategy = 15_u32..60] title_width: u32,
    #[strategy = 10_u32..30] title_height: u32,
) -> proptest::test_runner::TestCaseResult {
    let mut graph = graph(count + 3)?;
    let (outer, inner) = (NodeIndex::new(0), NodeIndex::new(1));
    let title_extent = extent(f64::from(title_width), f64::from(title_height))?;
    graph[outer].extent = title_extent;
    graph[inner] = Node { extent: title_extent, parent: Some(outer), .. };
    (2..count + 2).for_each(|index| {
        graph[NodeIndex::new(index)].parent = Some(inner);
        graph.add_edge(NodeIndex::new(index), NodeIndex::new(index + 1), ());
    });
    let label_extent = extent(11.0, 7.0)?;
    let drawing = layered::layout(&layered::Options { .. }, &mut NoopWorkControl, |_, weight| *weight, |_, ()| layered::Edge { label: Some(layered::Label { extent: label_extent, .. }), .. }, graph)?;
    iter::once((inner, outer)).chain((2..count + 2).map(|index| (NodeIndex::new(index), inner))).try_for_each(|(child, parent)| {
        let child = &drawing.graph[child];
        let parent = &drawing.graph[parent];
        let title = parent.label.ok_or(Failure::Missing(Missing::ClusterTitle))?;
        encloses(parent.frame, [child.frame, title]);
        prop_assert!(title.y1 <= child.frame.y0 + 1.0e-7, "title {title:?} is above child {:?}", child.frame);
        Ok(())
    })?;
    drawing.graph.edge_weights().try_for_each(|routed| {
        let label = routed.label.ok_or(Failure::Missing(Missing::RequestedLayeredEdgeLabel))?;
        assert_abs_diff_eq!(label.width(), 11.0, epsilon = 1.0e-7);
        assert_abs_diff_eq!(label.height(), 7.0, epsilon = 1.0e-7);
        Ok::<_, Failure>(())
    })?;
    canvas_encloses(&drawing);
    Ok(())
}

#[rstest]
#[case::width_only(40.0, 0.0)]
#[case::height_only(0.0, 14.0)]
fn one_dimensional_title_still_reserves_its_extent(#[case] width: f64, #[case] height: f64) -> Result<(), Failure> {
    let mut graph = graph(2)?;
    let (cluster, child) = (NodeIndex::new(0), NodeIndex::new(1));
    graph[cluster] = node(width, height)?;
    graph[child].parent = Some(cluster);
    let drawing = layered::layout(&layered::Options { .. }, &mut NoopWorkControl, |_, weight| *weight, |_, ()| layered::Edge { .. }, graph)?;
    let title = drawing.graph[cluster].label.ok_or(Failure::Missing(Missing::OneDimensionalTitle))?;
    assert_eq!(title.size(), Size::new(width, height), "title reserves every supplied dimension");
    encloses(drawing.graph[cluster].frame, [title]);
    assert!(title.y1 <= drawing.graph[child].frame.y0, "title is above child");
    Ok(())
}

#[test]
fn zero_size_leaf_keeps_its_center_and_route_endpoint() -> Result<(), Failure> {
    let mut graph = graph(2)?;
    let (source, target) = (NodeIndex::new(0), NodeIndex::new(1));
    graph[source] = node(0.0, 0.0)?;
    let edge = graph.add_edge(source, target, ());
    let drawing = layered::layout(&layered::Options { .. }, &mut NoopWorkControl, |_, weight| *weight, |_, ()| layered::Edge { interpolation: Interpolation::Linear, .. }, graph)?;
    let (start, end) = endpoints(&drawing.graph[edge].path)?;
    assert_eq!(drawing.graph[source].frame.size(), Size::ZERO);
    assert_eq!(start, drawing.graph[source].frame.center(), "a point leaf has a point clip boundary");
    assert_abs_diff_eq!(end.y, drawing.graph[target].frame.y0, epsilon = 1.0e-7);
    canvas_encloses(&drawing);
    Ok(())
}

#[test]
fn empty_layout_has_no_geometry() -> Result<(), Failure> {
    let drawing: Drawing<Node, ()> = layered::layout(&layered::Options { .. }, &mut NoopWorkControl, |_, weight| *weight, |_, ()| layered::Edge { .. }, graph(0)?)?;
    assert_eq!((drawing.graph.node_count(), drawing.graph.edge_count(), drawing.canvas.size()), (0, 0, Size::ZERO));
    Ok(())
}
