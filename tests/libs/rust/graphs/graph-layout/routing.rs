use core::iter;

use approx::assert_abs_diff_eq;
use kurbo::{BezPath, ParamCurve as _, PathEl, Point, Rect, Shape as _, Vec2};
use manatee::{Anchor, NoopWorkControl};
use petgraph::stable_graph::NodeIndex;
use rasm_graph_layout::{CurveStyle, Interpolation, Shape, force};
use rstest::rstest;
use strict_num::NormalizedF64;

use crate::{Failure, Missing, canvas_encloses, endpoints, extent, graph};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn on_boundary(shape: Shape, frame: Rect, point: Point) {
    let delta = point - frame.center();
    let (xx, yy) = ((delta.x / (frame.width() / 2.0)).abs(), (delta.y / (frame.height() / 2.0)).abs());
    let boundary = match shape {
        Shape::Rectangle => xx.max(yy),
        Shape::Ellipse => xx.hypot(yy),
        Shape::Diamond => xx + yy,
    };
    assert_abs_diff_eq!(boundary, 1.0, epsilon = 5.0e-4);
}

#[rstest]
#[case::rectangle(Shape::Rectangle)]
#[case::ellipse(Shape::Ellipse)]
#[case::diamond(Shape::Diamond)]
fn routed_endpoints_lie_on_shape_outline_including_loops(#[case] shape: Shape) -> Result<(), Failure> {
    let mut graph = graph(2)?;
    let (source, target) = (NodeIndex::new(0), NodeIndex::new(1));
    graph[source].shape = shape;
    graph[target].shape = shape;
    let outgoing = graph.add_edge(source, target, ());
    let self_loop = graph.add_edge(source, source, ());
    let label = extent(12.0, 8.0)?;
    let drawing = force::layout(&force::Options { .. }, &mut NoopWorkControl, |_, weight| *weight, |_, ()| force::Edge { label: Some(label), .. }, graph)?;
    let (start, finish) = endpoints(&drawing.graph[outgoing].path)?;
    on_boundary(shape, drawing.graph[source].frame, start);
    on_boundary(shape, drawing.graph[target].frame, finish);
    let (loop_start, loop_finish) = endpoints(&drawing.graph[self_loop].path)?;
    on_boundary(shape, drawing.graph[source].frame, loop_start);
    on_boundary(shape, drawing.graph[source].frame, loop_finish);
    assert!(loop_start.distance(loop_finish) > 1.0e-6, "self-loop has distinct endpoints");
    let frame = drawing.graph[source].frame;
    assert!(drawing.graph[self_loop].path.bounding_box().x1 > frame.x1, "loop extends beyond the node");
    canvas_encloses(&drawing);
    Ok(())
}

#[test]
fn opposite_anchor_ports_are_exact_edge_endpoints() -> Result<(), Failure> {
    let mut graph = graph(2)?;
    let (source, target) = (NodeIndex::new(0), NodeIndex::new(1));
    let edge = graph.add_edge(source, target, ());
    let drawing =
        force::layout(&force::Options { .. }, &mut NoopWorkControl, |_, weight| *weight, |_, ()| force::Edge { source_anchor: Some(Anchor::Right), target_anchor: Some(Anchor::Top), .. }, graph)?;
    let (start, finish) = endpoints(&drawing.graph[edge].path)?;
    let (source_frame, target_frame) = (drawing.graph[source].frame, drawing.graph[target].frame);
    assert_eq!(start, Point::new(source_frame.x1, source_frame.center().y));
    assert_eq!(finish, Point::new(target_frame.center().x, target_frame.y0));
    Ok(())
}

#[rstest]
#[case::even(4, &[-45.0, -15.0, 15.0, 45.0])]
#[case::odd(3, &[-30.0, 0.0, 30.0])]
fn parallel_and_reversed_edges_fan_symmetrically(#[case] count: usize, #[case] expected: &[f64]) -> Result<(), Failure> {
    let mut graph = graph(2)?;
    let (source, target) = (NodeIndex::new(0), NodeIndex::new(1));
    for index in 0..count {
        let (from, to) = if index.is_multiple_of(2) { (source, target) } else { (target, source) };
        graph.add_edge(from, to, ());
    }
    let drawing = force::layout(
        &force::Options { control_point_step_size: 30.0.try_into()?, .. },
        &mut NoopWorkControl,
        |_, weight| *weight,
        |_, ()| force::Edge { curve_style: CurveStyle::Segments, .. },
        graph,
    )?;
    let (from, to) = (drawing.graph[source].frame.center(), drawing.graph[target].frame.center());
    let normal = (to - from).normalize().turn_90();
    let midpoint = from.midpoint(to);
    let offsets = drawing
        .graph
        .edge_weights()
        .map(|edge| {
            let elements = edge.path.elements();
            match elements {
                [PathEl::MoveTo(_), PathEl::LineTo(bend), PathEl::LineTo(_)] => Ok((*bend - midpoint).dot(normal)),
                [PathEl::MoveTo(_), PathEl::LineTo(_)] => Ok(0.0),
                _ => Err(Failure::Missing(Missing::SegmentedParallelEdge)),
            }
        })
        .collect::<Result<Vec<_>, _>>()?;
    let mut offsets = offsets;
    offsets.sort_by(f64::total_cmp);
    assert_eq!(offsets.len(), expected.len(), "one fan offset per parallel edge");
    for (&actual, &offset) in iter::zip(&offsets, expected) {
        assert_abs_diff_eq!(actual, offset, epsilon = 1.0e-6);
    }
    Ok(())
}

fn looping(interpolation: Interpolation) -> Result<BezPath, Failure> {
    let mut graph = graph(1)?;
    let edge = graph.add_edge(NodeIndex::new(0), NodeIndex::new(0), ());
    let drawing = force::layout(&force::Options { .. }, &mut NoopWorkControl, |_, weight| *weight, |_, ()| force::Edge { interpolation, .. }, graph)?;
    Ok(drawing.graph[edge].path.clone())
}

fn linear_points() -> Result<Vec<Point>, Failure> {
    looping(Interpolation::Linear)?
        .elements()
        .iter()
        .map(|element| match element {
            PathEl::MoveTo(point) | PathEl::LineTo(point) => Ok(*point),
            _ => Err(Failure::Missing(Missing::LinearRoutePoint)),
        })
        .collect()
}

#[track_caller]
fn near(actual: Point, expected: Point) {
    assert_abs_diff_eq!(actual.x, expected.x, epsilon = 1.0e-7);
    assert_abs_diff_eq!(actual.y, expected.y, epsilon = 1.0e-7);
}

#[test]
fn d3_basis_controls_match_uniform_cubic_bspline() -> Result<(), Failure> {
    let points = linear_points()?;
    let basis = looping(Interpolation::Basis)?;
    let segments = basis.segments().collect::<Vec<_>>();
    let [first, second, ..] = &points else {
        return Err(Failure::Missing(Missing::LoopPoints));
    };
    assert_eq!(segments.len(), points.len() + 1, "D3 basis adds initial and terminal line");
    near(segments[0].start(), *first);
    near(segments[0].end(), Point::ORIGIN + (first.to_vec2() * 5.0 + second.to_vec2()) / 6.0);
    for (segment, [before, middle, after]) in iter::zip(&segments[1..segments.len() - 1], points.iter().copied().chain(points.last().copied()).collect::<Vec<_>>().array_windows::<3>()) {
        let cubic = segment.to_cubic();
        let (before, middle, after) = (before.to_vec2(), middle.to_vec2(), after.to_vec2());
        near(cubic.p1, Point::ORIGIN + (2.0 * before + middle) / 3.0);
        near(cubic.p2, Point::ORIGIN + (before + 2.0 * middle) / 3.0);
        near(cubic.p3, Point::ORIGIN + (before + 4.0 * middle + after) / 6.0);
    }
    near(segments.last().ok_or(Failure::Missing(Missing::TerminalLine))?.end(), *points.last().ok_or(Failure::Missing(Missing::LastPoint))?);
    Ok(())
}

#[rstest]
#[case::catmull_rom(0.0)]
#[case::half_tension(0.5)]
#[case::linear_limit(1.0)]
fn cardinal_matches_catmull_rom_tangent_control_points(#[case] tension: f64) -> Result<(), Failure> {
    let points = linear_points()?;
    let curve = looping(Interpolation::Cardinal(NormalizedF64::new(tension).ok_or(Failure::Missing(Missing::NormalizedTension))?))?;
    let tangents = |index: usize| match index {
        0 => Vec2::ZERO,
        last if last == points.len() - 1 => Vec2::ZERO,
        index => (points[index + 1] - points[index - 1]) * ((1.0 - tension) / 6.0),
    };
    assert_eq!(curve.segments().count(), points.len() - 1, "one segment for each pair of vertices");
    for (index, segment) in curve.segments().enumerate() {
        let cubic = segment.to_cubic();
        near(cubic.p0, points[index]);
        near(cubic.p1, points[index] + tangents(index));
        near(cubic.p2, points[index + 1] - tangents(index + 1));
        near(cubic.p3, points[index + 1]);
    }
    Ok(())
}
