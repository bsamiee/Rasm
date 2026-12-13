use core::f64::consts::{FRAC_1_SQRT_2, FRAC_PI_2, PI};
use core::iter;
use std::assert_matches;

use acadrust::entities::{
    BoundaryEdge, BoundaryPath, BoundaryPathFlags, CircularArcEdge, Ellipse, EllipticArcEdge, EntityType, Face3D, Hatch, HatchStyleType, InvisibleEdgeFlags, LineEdge, LwPolyline, LwVertex,
    PolylineEdge, Solid, Spline, SplineEdge, SplineFlags,
};
use acadrust::{Vector2, Vector3};
use approx::assert_abs_diff_eq;
use kurbo::{Affine, ParamCurve as _, ParamCurveArclen as _, ParamCurveNearest as _, PathEl, Point, Shape as _};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_drawing::Element;
use rasm_dwg::linework::{Projection, layers};
use rasm_dwg::{CadError, Refusal};
use rstest::rstest;
use typed_floats::as_const;

use crate::{Failure, Missing, PROJECTION, mm_doc};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn stroke_paths(doc: &mut acadrust::CadDocument, proj: &Projection) -> Result<Vec<kurbo::BezPath>, Failure> {
    let (_, out) = layers(doc, proj)?;
    Ok(out
        .into_iter()
        .flat_map(|layer| layer.elements)
        .filter_map(|el| match el {
            Element::Stroke { path, .. } => Some(path.into_inner()),
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
        })
        .collect())
}

fn fill_areas(doc: &mut acadrust::CadDocument, proj: &Projection) -> Result<Vec<f64>, Failure> {
    let (_, out) = layers(doc, proj)?;
    Ok(out
        .into_iter()
        .flat_map(|layer| layer.elements)
        .filter_map(|el| match el {
            Element::Fill { region, .. } => Some(region.area()),
            Element::Stroke { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
        })
        .collect())
}

#[test]
fn rational_quadratic_nurbs_quarter_circle_matches_unit_radius_within_tolerance() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let spline = Spline {
        degree: 2,
        flags: SplineFlags { rational: true, planar: true, ..SplineFlags::new() },
        knots: vec![0.0, 0.0, 0.0, 1.0, 1.0, 1.0],
        control_points: vec![Vector3::new(1.0, 0.0, 0.0), Vector3::new(1.0, 1.0, 0.0), Vector3::new(0.0, 1.0, 0.0)],
        weights: vec![1.0, FRAC_1_SQRT_2, 1.0],
        ..Spline::new()
    };
    doc.add_entity(EntityType::Spline(spline))?;
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-4);
    let paths = stroke_paths(&mut doc, &Projection { tolerance, .. })?;
    assert_eq!(paths.len(), 1);
    let points: Vec<Point> = paths[0].elements().iter().filter_map(PathEl::end_point).collect();
    assert!(points.len() >= 4, "quarter circle must subdivide smoothly");
    assert_abs_diff_eq!(points[0].x, 1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(points[0].y, 0.0, epsilon = 1.0e-12);
    let last = *points.last().ok_or(Failure::Missing(Missing::LastPoint))?;
    assert_abs_diff_eq!(last.x, 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(last.y, 1.0, epsilon = 1.0e-12);
    points.iter().for_each(|point| assert_abs_diff_eq!(point.to_vec2().hypot(), 1.0, epsilon = 2.0 * tolerance.get()));
    Ok(())
}

#[rstest]
#[case::early_transition([1e-200, FRAC_1_SQRT_2 * 1e-100, 1.0])]
#[case::late_transition([1.0, FRAC_1_SQRT_2 * 1e-100, 1e-200])]
fn projective_reparameterization_preserves_quarter_circle(#[case] weights: [f64; 3]) -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.add_entity(EntityType::Spline(Spline {
        degree: 2,
        flags: SplineFlags { rational: true, planar: true, ..SplineFlags::new() },
        knots: vec![0.0, 0.0, 0.0, 1.0, 1.0, 1.0],
        control_points: vec![Vector3::new(1.0, 0.0, 0.0), Vector3::new(1.0, 1.0, 0.0), Vector3::new(0.0, 1.0, 0.0)],
        weights: weights.to_vec(),
        ..Spline::new()
    }))?;
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-4);
    let paths = stroke_paths(&mut doc, &Projection { tolerance, .. })?;
    let [path] = paths.as_slice().as_array().ok_or(Failure::Missing(Missing::ReparameterizedQuarterCircle))?;
    (0..=16).map(|index| f64::from(index) * FRAC_PI_2 / 16.0).for_each(|angle| {
        let expected = Point::new(angle.cos(), angle.sin());
        let squared_distance = path.segments().map(|segment| segment.nearest(expected, 1.0e-8).distance_sq).fold(f64::INFINITY, f64::min);
        assert!(squared_distance.sqrt() <= tolerance.get(), "Quarter-circle point {expected:?} missed by {} with weights {weights:?}", squared_distance.sqrt());
    });
    assert_abs_diff_eq!(path.perimeter(1.0e-8), FRAC_PI_2, epsilon = tolerance.get() * 4.0);
    Ok(())
}

#[rstest]
#[case::tiny_middle_weight(
    vec![Vector3::new(1e308, 0.0, 0.0), Vector3::new(1e308, 1e308, 0.0), Vector3::new(0.0, 1e308, 0.0)],
    vec![1e308, 1e-308, 1e308]
)]
#[case::extreme_weight_disparity(
    vec![Vector3::new(0.0, 0.0, 0.0), Vector3::new(1.0, 1.0, 0.0), Vector3::new(2.0, 0.0, 0.0)],
    vec![1e-308, 1.0, 1e-308]
)]
#[case::huge_coords_dominant_middle_weight(
    vec![Vector3::new(1e308, 0.0, 0.0), Vector3::new(0.0, 1e308, 0.0), Vector3::new(-1e308, 0.0, 0.0)],
    vec![1e-308, 1e308, 1e-308]
)]
fn extreme_rational_nurbs_weights_terminate_without_infinite_loop_or_nan(#[case] control_points: Vec<Vector3>, #[case] weights: Vec<f64>) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let scale = control_points.iter().map(|point| point.x.abs().max(point.y.abs())).fold(0.0, f64::max);
    let endpoints = [0, 2].map(|index| Point::new(control_points[index].x / scale, control_points[index].y / scale));
    let spline = Spline { degree: 2, flags: SplineFlags { rational: true, planar: true, ..SplineFlags::new() }, knots: vec![0.0, 0.0, 0.0, 1.0, 1.0, 1.0], control_points, weights, ..Spline::new() };
    doc.add_entity(EntityType::Spline(spline))?;
    let paths = stroke_paths(&mut doc, &PROJECTION)?;
    let [path] = paths.as_slice().as_array().ok_or(Failure::Missing(Missing::FiniteRationalSpline))?;
    assert!(path.is_finite(), "{path:?}");
    let normalized = Affine::scale(scale.recip()) * path;
    let actual = [normalized.elements().first(), normalized.elements().last()]
        .map(|end| end.and_then(PathEl::end_point).ok_or(Failure::Missing(Missing::SplineEndpoint)))
        .into_iter()
        .try_collect::<Vec<_>>()?;
    iter::zip(actual, endpoints).for_each(|(got, want)| {
        assert_abs_diff_eq!(got.x, want.x, epsilon = 1.0e-12);
        assert_abs_diff_eq!(got.y, want.y, epsilon = 1.0e-12);
    });
    Ok(())
}

#[test]
fn negative_spline_degree_refuses_out_of_range_code() -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.add_entity(EntityType::Spline(Spline { degree: -1, control_points: vec![Vector3::ZERO, Vector3::UNIT_X], ..Spline::new() }))?;
    assert_matches!(layers(&mut doc, &PROJECTION), Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Range(_), .. }));
    Ok(())
}

#[test]
fn degenerate_zero_axis_ellipse_does_not_divide_by_zero() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let ellipse = Ellipse { center: Vector3::new(1.0, 2.0, 0.0), major_axis: Vector3::ZERO, minor_axis_ratio: 0.5, start_parameter: 0.0, end_parameter: PI, normal: Vector3::UNIT_Z, ..Ellipse::new() };
    doc.add_entity(EntityType::Ellipse(ellipse))?;
    let paths = stroke_paths(&mut doc, &PROJECTION)?;
    assert!(paths.is_empty(), "zero-axis ellipse must produce no NaN stroke");
    Ok(())
}

#[test]
fn face3d_with_all_edges_invisible_produces_empty_output_without_error() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let mut face = Face3D::new(Vector3::new(0.0, 0.0, 0.0), Vector3::new(10.0, 0.0, 0.0), Vector3::new(10.0, 10.0, 0.0), Vector3::new(0.0, 10.0, 0.0));
    face.invisible_edges = InvisibleEdgeFlags::from_bits(1 | 2 | 4 | 8);
    doc.add_entity(EntityType::Face3D(face))?;
    let paths = stroke_paths(&mut doc, &PROJECTION)?;
    assert!(paths.is_empty(), "all-invisible Face3D must emit no geometry and no error");
    Ok(())
}

#[rstest]
#[case::first_edge_hidden(1, vec![(Point::new(8.0, 0.0), Point::new(8.0, 5.0)), (Point::new(8.0, 5.0), Point::new(0.0, 5.0)), (Point::new(0.0, 5.0), Point::ORIGIN)])]
#[case::opposite_edges_hidden(1 | 4, vec![(Point::new(8.0, 0.0), Point::new(8.0, 5.0)), (Point::new(0.0, 5.0), Point::ORIGIN)])]
fn face3d_omits_only_the_invisible_edges(#[case] hidden: u8, #[case] expected: Vec<(Point, Point)>) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let mut face = Face3D::new(Vector3::ZERO, Vector3::new(8.0, 0.0, 0.0), Vector3::new(8.0, 5.0, 0.0), Vector3::new(0.0, 5.0, 0.0));
    face.invisible_edges = InvisibleEdgeFlags::from_bits(hidden);
    doc.add_entity(EntityType::Face3D(face))?;
    let paths = stroke_paths(&mut doc, &PROJECTION)?;
    let [path] = paths.as_slice().as_array().ok_or(Failure::Missing(Missing::VisibleFaceEdges))?;
    assert_eq!(path.segments().map(|segment| (segment.start(), segment.end())).collect::<Vec<_>>(), expected);
    Ok(())
}

#[test]
fn solid_reorders_corners_1_2_4_3_into_convex_unit_square() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let solid = Solid::new(Vector3::new(0.0, 0.0, 0.0), Vector3::new(10.0, 0.0, 0.0), Vector3::new(0.0, 10.0, 0.0), Vector3::new(10.0, 10.0, 0.0));
    doc.add_entity(EntityType::Solid(solid))?;
    let areas = fill_areas(&mut doc, &PROJECTION)?;
    assert_eq!(areas.len(), 1);
    assert_abs_diff_eq!(areas[0], 100.0, epsilon = 1.0e-6);
    Ok(())
}

#[rstest]
#[case::semicircle_ccw(1.0, PI, -1.0)]
#[case::semicircle_cw(-1.0, PI, 1.0)]
#[case::quarter_ccw(2.0_f64.sqrt() - 1.0, FRAC_PI_2 * 2.0_f64.sqrt(), 1.0 - 2.0_f64.sqrt())]
#[case::quarter_cw(1.0 - 2.0_f64.sqrt(), FRAC_PI_2 * 2.0_f64.sqrt(), 2.0_f64.sqrt() - 1.0)]
#[case::major_ccw(2.0, 5.0 * (2.0_f64).atan(), -2.0)]
#[case::major_cw(-2.0, 5.0 * (2.0_f64).atan(), 2.0)]
#[case::straight(0.0, 2.0, 0.0)]
fn lwpolyline_bulge_arc_length_matches_analytical_formula(#[case] bulge: f64, #[case] want_len: f64, #[case] sagitta: f64) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let polyline = LwPolyline { vertices: vec![LwVertex::with_bulge(Vector2::new(-1.0, 0.0), bulge), LwVertex::new(Vector2::new(1.0, 0.0))], is_closed: false, ..LwPolyline::new() };
    doc.add_entity(EntityType::LwPolyline(polyline))?;
    let paths = stroke_paths(&mut doc, &Projection { tolerance: as_const!(StrictlyPositiveFinite, 1.0e-5), .. })?;
    assert_eq!(paths.len(), 1);
    let got_len: f64 = paths[0].segments().map(|seg| seg.arclen(1.0e-7)).sum();
    assert_abs_diff_eq!(got_len, want_len, epsilon = 1.0e-3);
    let bounds = paths[0].bounding_box();
    assert_abs_diff_eq!(bounds.y0, sagitta.min(0.0), epsilon = 1.0e-4);
    assert_abs_diff_eq!(bounds.y1, sagitta.max(0.0), epsilon = 1.0e-4);
    Ok(())
}

#[rstest]
#[case::zero_span(0.0)]
#[case::subnormal_span(1.0e-310)]
fn tapered_lwpolyline_ribbon_matches_trapezoid_area_and_survives_zero_span(#[case] span: f64) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let mut v0 = LwVertex::new(Vector2::new(0.0, 0.0));
    v0.start_width = 1.0;
    v0.end_width = 2.0;
    let mut v1 = LwVertex::new(Vector2::new(span, 0.0));
    v1.start_width = 2.0;
    v1.end_width = 6.0;
    let v2 = LwVertex::new(Vector2::new(10.0, 0.0));
    doc.add_entity(EntityType::LwPolyline(LwPolyline { vertices: vec![v0, v1, v2], is_closed: false, ..LwPolyline::new() }))?;
    let areas = fill_areas(&mut doc, &PROJECTION)?;
    assert_eq!(areas.len(), 1);
    assert_abs_diff_eq!(areas[0], 40.0, epsilon = 1.0e-2);
    Ok(())
}

#[rstest]
#[case::ordinary(Vector3::UNIT_Z, Point::new(2.0, 3.0), Point::new(7.0, 11.0))]
#[case::mirrored(Vector3::new(0.0, 0.0, -1.0), Point::new(-2.0, 3.0), Point::new(-7.0, 11.0))]
#[case::tilted(Vector3::new(0.0, FRAC_1_SQRT_2, FRAC_1_SQRT_2), Point::new(-2.0, FRAC_1_SQRT_2), Point::new(-7.0, -7.0 * FRAC_1_SQRT_2))]
fn lightweight_polyline_projects_object_axes_and_elevation(#[case] normal: Vector3, #[case] start: Point, #[case] end: Point) -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.add_entity(EntityType::LwPolyline(LwPolyline { vertices: vec![LwVertex::new(Vector2::new(2.0, 3.0)), LwVertex::new(Vector2::new(7.0, 11.0))], normal, elevation: 4.0, ..LwPolyline::new() }))?;
    let paths = stroke_paths(&mut doc, &PROJECTION)?;
    let [path] = paths.as_slice().as_array().ok_or(Failure::Missing(Missing::OcsProjectedPath))?;
    let (got_start, got_end) = match path.elements() {
        [PathEl::MoveTo(got_start), PathEl::LineTo(got_end)] => Ok((got_start, got_end)),
        _ => Err(Failure::Missing(Missing::ProjectedSegment)),
    }?;
    assert_abs_diff_eq!(got_start.x, start.x, epsilon = 1.0e-12);
    assert_abs_diff_eq!(got_start.y, start.y, epsilon = 1.0e-12);
    assert_abs_diff_eq!(got_end.x, end.x, epsilon = 1.0e-12);
    assert_abs_diff_eq!(got_end.y, end.y, epsilon = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::normal(HatchStyleType::Normal, 100.0 - 36.0 + 4.0)]
#[case::outer(HatchStyleType::Outer, 100.0 - 36.0)]
#[case::ignore(HatchStyleType::Ignore, 100.0)]
fn hatch_island_styles_compute_exact_nested_areas(#[case] style: HatchStyleType, #[case] want_area: f64) -> Result<(), Failure> {
    let square = |half: f64| BoundaryPath {
        flags: BoundaryPathFlags::from_bits(BoundaryPathFlags::EXTERNAL.bits() | BoundaryPathFlags::POLYLINE.bits()),
        edges: vec![BoundaryEdge::Polyline(PolylineEdge {
            vertices: vec![Vector3::new(-half, -half, 0.0), Vector3::new(half, -half, 0.0), Vector3::new(half, half, 0.0), Vector3::new(-half, half, 0.0)],
            is_closed: true,
        })],
        boundary_handles: Vec::new(),
    };
    let mut doc = mm_doc();
    doc.add_entity(EntityType::Hatch(Box::new(Hatch { paths: vec![square(5.0), square(3.0), square(1.0)], style, ..Hatch::solid() })))?;
    let areas = fill_areas(&mut doc, &PROJECTION)?;
    assert_eq!(areas.len(), 1);
    assert_abs_diff_eq!(areas[0], want_area, epsilon = 1.0e-4);
    Ok(())
}

#[test]
fn hatch_supports_line_circular_elliptic_and_spline_boundary_edges() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let circle_path = BoundaryPath {
        flags: BoundaryPathFlags::EXTERNAL,
        edges: vec![BoundaryEdge::CircularArc(CircularArcEdge { center: Vector2::new(0.0, 0.0), radius: 5.0, start_angle: 0.0, end_angle: 2.0 * PI, counter_clockwise: true })],
        boundary_handles: Vec::new(),
    };
    let ellipse_path = BoundaryPath {
        flags: BoundaryPathFlags::EXTERNAL,
        edges: vec![BoundaryEdge::EllipticArc(EllipticArcEdge {
            center: Vector2::new(20.0, 0.0),
            major_axis_endpoint: Vector2::new(4.0, 0.0),
            minor_axis_ratio: 0.5,
            start_angle: 0.0,
            end_angle: 2.0 * PI,
            counter_clockwise: true,
        })],
        boundary_handles: Vec::new(),
    };
    let mixed_path = BoundaryPath {
        flags: BoundaryPathFlags::EXTERNAL,
        edges: vec![
            BoundaryEdge::Line(LineEdge { start: Vector2::new(40.0, 0.0), end: Vector2::new(44.0, 0.0) }),
            BoundaryEdge::Line(LineEdge { start: Vector2::new(44.0, 0.0), end: Vector2::new(44.0, 4.0) }),
            BoundaryEdge::Spline(SplineEdge {
                degree: 1,
                rational: false,
                periodic: false,
                knots: vec![0.0, 0.0, 1.0, 1.0],
                control_points: vec![Vector3::new(44.0, 4.0, 1.0), Vector3::new(40.0, 0.0, 1.0)],
                fit_points: Vec::new(),
                start_tangent: Vector2::ZERO,
                end_tangent: Vector2::ZERO,
            }),
        ],
        boundary_handles: Vec::new(),
    };
    doc.add_entity(EntityType::Hatch(Box::new(Hatch { paths: vec![circle_path, ellipse_path, mixed_path], ..Hatch::solid() })))?;
    let areas = fill_areas(&mut doc, &Projection { tolerance: as_const!(StrictlyPositiveFinite, 1.0e-4), .. })?;
    assert_eq!(areas.len(), 1);
    let want = 33.0_f64.mul_add(PI, 8.0);
    assert_abs_diff_eq!(areas[0], want, epsilon = 0.05);
    Ok(())
}

#[rstest]
#[case::counterclockwise(0.0, FRAC_PI_2, true)]
#[case::clockwise(FRAC_PI_2, 0.0, false)]
fn elliptic_hatch_arc_orientation_preserves_the_quarter_sector(#[case] start_angle: f64, #[case] end_angle: f64, #[case] counter_clockwise: bool) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let boundary = BoundaryPath {
        flags: BoundaryPathFlags::EXTERNAL,
        edges: vec![BoundaryEdge::EllipticArc(EllipticArcEdge {
            center: Vector2::ZERO,
            major_axis_endpoint: Vector2::new(4.0, 0.0),
            minor_axis_ratio: 0.5,
            start_angle,
            end_angle,
            counter_clockwise,
        })],
        boundary_handles: Vec::new(),
    };
    doc.add_entity(EntityType::Hatch(Box::new(Hatch { paths: vec![boundary], ..Hatch::solid() })))?;
    let (_, out) = layers(&mut doc, &Projection { tolerance: as_const!(StrictlyPositiveFinite, 1.0e-5), .. })?;
    let region = out
        .into_iter()
        .flat_map(|layer| layer.elements)
        .find_map(|element| match element {
            Element::Fill { region, .. } => Some(region),
            Element::Stroke { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
        })
        .ok_or(Failure::Missing(Missing::EllipticHatchRegion))?;
    let bounds = region.bounding_box();
    assert_abs_diff_eq!(region.area(), 2.0_f64.mul_add(PI, -4.0), epsilon = 1.0e-4);
    assert_abs_diff_eq!(bounds.x0, 0.0, epsilon = 1.0e-5);
    assert_abs_diff_eq!(bounds.y0, 0.0, epsilon = 1.0e-5);
    assert_abs_diff_eq!(bounds.x1, 4.0, epsilon = 1.0e-5);
    assert_abs_diff_eq!(bounds.y1, 2.0, epsilon = 1.0e-5);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(64))]
fn nurbs_knot_insertion_preserves_curve_geometry(
    #[strategy = 0.1_f64..0.9] knot: f64,
    #[strategy = -20.0_f64..20.0] x1: f64,
    #[strategy = -20.0_f64..20.0] y1: f64,
    #[strategy = -20.0_f64..20.0] x2: f64,
    #[strategy = -20.0_f64..20.0] y2: f64,
) {
    let poles = [Vector3::new(0.0, 0.0, 0.0), Vector3::new(x1, y1, 0.0), Vector3::new(x2, y2, 0.0), Vector3::new(10.0, 0.0, 0.0)];
    let q0 = poles[0];
    let q1 = poles[0] * (1.0 - knot) + poles[1] * knot;
    let q2 = poles[1] * (1.0 - knot) + poles[2] * knot;
    let q3 = poles[2] * (1.0 - knot) + poles[3] * knot;
    let q4 = poles[3];
    let mut doc_a = mm_doc();
    doc_a
        .add_entity(EntityType::Spline(Spline { degree: 3, knots: vec![0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0], control_points: poles.to_vec(), ..Spline::new() }))
        .map_err(|error| TestCaseError::fail(error.to_string()))?;
    let mut doc_b = mm_doc();
    doc_b
        .add_entity(EntityType::Spline(Spline { degree: 3, knots: vec![0.0, 0.0, 0.0, 0.0, knot, 1.0, 1.0, 1.0, 1.0], control_points: vec![q0, q1, q2, q3, q4], ..Spline::new() }))
        .map_err(|error| TestCaseError::fail(error.to_string()))?;
    let proj = Projection { tolerance: as_const!(StrictlyPositiveFinite, 1.0e-4), .. };
    let pa = stroke_paths(&mut doc_a, &proj).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let pb = stroke_paths(&mut doc_b, &proj).map_err(|error| TestCaseError::fail(error.to_string()))?;
    prop_assert_eq!(pa.len(), 1);
    prop_assert_eq!(pb.len(), 1);
    let len_a: f64 = pa[0].segments().map(|segment| segment.arclen(1.0e-6)).sum();
    let len_b: f64 = pb[0].segments().map(|segment| segment.arclen(1.0e-6)).sum();
    prop_assert!((len_a - len_b).abs() <= 1.0e-3, "len_a={} len_b={}", len_a, len_b);
    let bb_a = pa[0].bounding_box();
    let bb_b = pb[0].bounding_box();
    prop_assert!((bb_a.x0 - bb_b.x0).abs() <= 1.0e-3 && (bb_a.x1 - bb_b.x1).abs() <= 1.0e-3);
    prop_assert!((bb_a.y0 - bb_b.y0).abs() <= 1.0e-3 && (bb_a.y1 - bb_b.y1).abs() <= 1.0e-3);
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn rational_quadratic_knot_insertion_preserves_bernstein_curve(#[strategy = 0.05_f64..0.95] knot: f64, #[strategy = 0.05_f64..8.0] weight: f64) {
    let poles = [Vector3::new(1.0, -2.0, 0.0), Vector3::new(3.0, 7.0, 0.0), Vector3::new(8.0, 2.0, 0.0)];
    let weights = [1.0, weight, 0.5];
    let blended = |index: usize| {
        let left = (1.0 - knot) * weights[index];
        let right = knot * weights[index + 1];
        ((poles[index] * left + poles[index + 1] * right) / (left + right), left + right)
    };
    let ((middle_left, left_weight), (middle_right, right_weight)) = (blended(0), blended(1));
    let projected = Projection { tolerance: as_const!(StrictlyPositiveFinite, 1.0e-4), .. };
    [
        (poles.to_vec(), weights.to_vec(), vec![0.0, 0.0, 0.0, 1.0, 1.0, 1.0]),
        (vec![poles[0], middle_left, middle_right, poles[2]], vec![weights[0], left_weight, right_weight, weights[2]], vec![0.0, 0.0, 0.0, knot, 1.0, 1.0, 1.0]),
    ]
    .into_iter()
    .try_for_each(|(control_points, span_weights, knots)| {
        let mut doc = mm_doc();
        doc.add_entity(EntityType::Spline(Spline {
            degree: 2,
            flags: SplineFlags { rational: true, planar: true, ..SplineFlags::new() },
            control_points,
            weights: span_weights,
            knots,
            ..Spline::new()
        }))
        .map_err(|error| TestCaseError::fail(error.to_string()))?;
        let paths = stroke_paths(&mut doc, &projected).map_err(|error| TestCaseError::fail(error.to_string()))?;
        let [path] = paths.as_slice().as_array().ok_or_else(|| TestCaseError::fail("one rational spline expected"))?;
        (0..=32).map(|index| f64::from(index) / 32.0).try_for_each(|parameter| {
            let basis = [(1.0 - parameter).powi(2), 2.0 * parameter * (1.0 - parameter) * weight, 0.5 * parameter.powi(2)];
            let numerator = iter::zip(poles, basis).fold(Vector3::ZERO, |sum, (pole, basis)| sum + pole * basis);
            let want = numerator / basis.into_iter().sum::<f64>();
            let distance = path.segments().map(|segment| segment.nearest(Point::new(want.x, want.y), 1.0e-8).distance_sq).fold(f64::INFINITY, f64::min).sqrt();
            prop_assert!(distance <= 1.0e-4, "curve misses the Bernstein point {want:?} by {distance} at {parameter}");
            Ok(())
        })
    })?;
}
