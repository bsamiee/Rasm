use core::f64::consts::{FRAC_1_SQRT_2, FRAC_PI_2, PI};
use core::iter;
use core::panic::Location;
use std::assert_matches;

use acadrust::entities::{
    BoundaryEdge, BoundaryPath, CircularArcEdge, Ellipse, EllipticArcEdge, EntityType, Face3D, Hatch, HatchStyleType, InvisibleEdgeFlags, LineEdge, LwPolyline, LwVertex, PolylineEdge, Solid, Spline,
    SplineEdge, SplineFlags,
};
use acadrust::{CadDocument, Vector2, Vector3};
use approx::assert_abs_diff_eq;
use kurbo::{BezPath, ParamCurve as _, ParamCurveNearest as _, PathEl, Point, Shape as _};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, property_test};
use rasm_drawing::Element;
use rasm_drawing::regions::Region;
use rasm_dwg::{CadError, Projection, Refusal};
use rstest::rstest;
use typed_floats::as_const;

use crate::{Failure, PROJECTION, drawing, only, projected_elements, stroke_paths};

// --- [CONSTANTS] -----------------------------------------------------------------------

const CURVE_PROJECTION: Projection = Projection { tolerance: as_const!(StrictlyPositiveFinite, 1.0e-4), .. };

// --- [OPERATIONS] ----------------------------------------------------------------------

fn fill_regions(doc: &mut CadDocument, projection: &Projection) -> Result<impl Iterator<Item = Region> + use<>, Failure> {
    Ok(projected_elements(doc, projection)?.filter_map(|element| match element {
        Element::Fill { region, .. } => Some(region),
        Element::Stroke { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    }))
}

fn rational_quadratic(control_points: Vec<Vector3>, weights: Vec<f64>) -> Spline {
    Spline { flags: SplineFlags { rational: true, planar: true, ..SplineFlags::new() }, weights, ..Spline::from_control_points(2, control_points) }
}

fn quarter_circle(weights: [f64; 3]) -> Result<BezPath, Failure> {
    let poles = vec![Vector3::UNIT_X, Vector3::new(1.0, 1.0, 0.0), Vector3::UNIT_Y];
    let mut doc = drawing(EntityType::Spline(rational_quadratic(poles, weights.to_vec())))?;
    Ok(only(stroke_paths(&mut doc, &CURVE_PROJECTION)?).ok_or(Location::caller())?)
}

fn path_distance(path: &BezPath, point: Point) -> f64 { path.segments().map(|segment| segment.nearest(point, 1.0e-8).distance_sq).fold(f64::INFINITY, f64::min).sqrt() }

fn external_boundary(edges: impl IntoIterator<Item = BoundaryEdge>) -> BoundaryPath {
    let mut path = BoundaryPath::external();
    edges.into_iter().for_each(|edge| path.add_edge(edge));
    path
}

#[test]
fn rational_quadratic_nurbs_quarter_circle_matches_unit_radius_within_tolerance() -> Result<(), Failure> {
    let path = quarter_circle([1.0, FRAC_1_SQRT_2, 1.0])?;
    let points = path.elements().iter().filter_map(PathEl::end_point).collect::<Vec<_>>();
    assert!(points.len() >= 4, "quarter circle must subdivide smoothly");
    assert_abs_diff_eq!(points[0].x, 1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(points[0].y, 0.0, epsilon = 1.0e-12);
    let last = *points.last().ok_or(Location::caller())?;
    assert_abs_diff_eq!(last.x, 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(last.y, 1.0, epsilon = 1.0e-12);
    points.iter().for_each(|point| assert_abs_diff_eq!(point.to_vec2().hypot(), 1.0, epsilon = 2.0 * CURVE_PROJECTION.tolerance.get()));
    Ok(())
}

#[rstest]
#[case::early_transition([1e-200, FRAC_1_SQRT_2 * 1e-100, 1.0])]
#[case::late_transition([1.0, FRAC_1_SQRT_2 * 1e-100, 1e-200])]
fn projective_reparameterization_preserves_quarter_circle(#[case] weights: [f64; 3]) -> Result<(), Failure> {
    let path = quarter_circle(weights)?;
    let tolerance = CURVE_PROJECTION.tolerance.get();
    (0..=16).map(|index| f64::from(index) * FRAC_PI_2 / 16.0).for_each(|angle| {
        let expected = Point::new(angle.cos(), angle.sin());
        let distance = path_distance(&path, expected);
        assert!(distance <= tolerance, "Quarter-circle point {expected:?} missed by {distance} with weights {weights:?}");
    });
    assert_abs_diff_eq!(path.perimeter(1.0e-8), FRAC_PI_2, epsilon = tolerance * 4.0);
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
    let scale = control_points.iter().map(|point| point.x.abs().max(point.y.abs())).fold(0.0, f64::max);
    let endpoints = [0, 2].map(|index| Point::new(control_points[index].x / scale, control_points[index].y / scale));
    let mut doc = drawing(EntityType::Spline(rational_quadratic(control_points, weights)))?;
    let path = only(stroke_paths(&mut doc, &PROJECTION)?).ok_or(Location::caller())?;
    assert!(path.is_finite(), "{path:?}");
    let inverse_scale = scale.recip();
    iter::zip([path.elements().first(), path.elements().last()], endpoints).try_for_each(|(element, want)| {
        let got = element.and_then(PathEl::end_point).ok_or(Location::caller())?;
        assert_abs_diff_eq!(got.x * inverse_scale, want.x, epsilon = 1.0e-12);
        assert_abs_diff_eq!(got.y * inverse_scale, want.y, epsilon = 1.0e-12);
        Ok(())
    })
}

#[test]
fn negative_spline_degree_refuses_out_of_range_code() -> Result<(), Failure> {
    let mut doc = drawing(EntityType::Spline(Spline { degree: -1, control_points: vec![Vector3::ZERO, Vector3::UNIT_X], ..Spline::new() }))?;
    assert_matches!(PROJECTION.layers(&mut doc), Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Range(_), .. }));
    Ok(())
}

#[test]
fn degenerate_zero_axis_ellipse_does_not_divide_by_zero() -> Result<(), Failure> {
    let ellipse = Ellipse { center: Vector3::new(1.0, 2.0, 0.0), major_axis: Vector3::ZERO, minor_axis_ratio: 0.5, start_parameter: 0.0, end_parameter: PI, normal: Vector3::UNIT_Z, ..Ellipse::new() };
    let mut doc = drawing(EntityType::Ellipse(ellipse))?;
    assert!(stroke_paths(&mut doc, &PROJECTION)?.next().is_none(), "zero-axis ellipse must produce no NaN stroke");
    Ok(())
}

#[test]
fn face3d_with_all_edges_invisible_produces_empty_output_without_error() -> Result<(), Failure> {
    let face = Face3D::new(Vector3::ZERO, Vector3::new(10.0, 0.0, 0.0), Vector3::new(10.0, 10.0, 0.0), Vector3::new(0.0, 10.0, 0.0)).with_invisible_edges(InvisibleEdgeFlags::from_bits(1 | 2 | 4 | 8));
    let mut doc = drawing(EntityType::Face3D(face))?;
    assert!(stroke_paths(&mut doc, &PROJECTION)?.next().is_none(), "all-invisible Face3D must emit no geometry and no error");
    Ok(())
}

#[rstest]
#[case::first_edge_hidden(1, vec![(Point::new(8.0, 0.0), Point::new(8.0, 5.0)), (Point::new(8.0, 5.0), Point::new(0.0, 5.0)), (Point::new(0.0, 5.0), Point::ORIGIN)])]
#[case::opposite_edges_hidden(1 | 4, vec![(Point::new(8.0, 0.0), Point::new(8.0, 5.0)), (Point::new(0.0, 5.0), Point::ORIGIN)])]
fn face3d_omits_only_the_invisible_edges(#[case] hidden: u8, #[case] expected: Vec<(Point, Point)>) -> Result<(), Failure> {
    let face = Face3D::new(Vector3::ZERO, Vector3::new(8.0, 0.0, 0.0), Vector3::new(8.0, 5.0, 0.0), Vector3::new(0.0, 5.0, 0.0)).with_invisible_edges(InvisibleEdgeFlags::from_bits(hidden));
    let mut doc = drawing(EntityType::Face3D(face))?;
    let path = only(stroke_paths(&mut doc, &PROJECTION)?).ok_or(Location::caller())?;
    assert_eq!(path.segments().map(|segment| (segment.start(), segment.end())).collect::<Vec<_>>(), expected);
    Ok(())
}

#[test]
fn solid_reorders_corners_1_2_4_3_into_convex_unit_square() -> Result<(), Failure> {
    let solid = Solid::new(Vector3::ZERO, Vector3::new(10.0, 0.0, 0.0), Vector3::new(0.0, 10.0, 0.0), Vector3::new(10.0, 10.0, 0.0));
    let mut doc = drawing(EntityType::Solid(solid))?;
    let region = only(fill_regions(&mut doc, &PROJECTION)?).ok_or(Location::caller())?;
    assert_abs_diff_eq!(region.area(), 100.0, epsilon = 1.0e-6);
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
    let polyline = LwPolyline { vertices: vec![LwVertex::with_bulge(Vector2::new(-1.0, 0.0), bulge), LwVertex::from_coords(1.0, 0.0)], ..LwPolyline::new() };
    let mut doc = drawing(EntityType::LwPolyline(polyline))?;
    let path = only(stroke_paths(&mut doc, &Projection { tolerance: as_const!(StrictlyPositiveFinite, 1.0e-5), .. })?).ok_or(Location::caller())?;
    let got_len = path.perimeter(1.0e-7);
    assert_abs_diff_eq!(got_len, want_len, epsilon = 1.0e-3);
    let bounds = path.bounding_box();
    assert_abs_diff_eq!(bounds.y0, sagitta.min(0.0), epsilon = 1.0e-4);
    assert_abs_diff_eq!(bounds.y1, sagitta.max(0.0), epsilon = 1.0e-4);
    Ok(())
}

#[rstest]
#[case::zero_span(0.0)]
#[case::subnormal_span(1.0e-310)]
fn tapered_lwpolyline_ribbon_matches_trapezoid_area_and_survives_zero_span(#[case] span: f64) -> Result<(), Failure> {
    let vertices = [(0.0, 1.0, 2.0), (span, 2.0, 6.0), (10.0, 0.0, 0.0)].into_iter().map(|(x, start_width, end_width)| LwVertex { start_width, end_width, ..LwVertex::from_coords(x, 0.0) }).collect();
    let mut doc = drawing(EntityType::LwPolyline(LwPolyline { vertices, ..LwPolyline::new() }))?;
    let region = only(fill_regions(&mut doc, &PROJECTION)?).ok_or(Location::caller())?;
    assert_abs_diff_eq!(region.area(), 40.0, epsilon = 1.0e-2);
    Ok(())
}

#[rstest]
#[case::ordinary(Vector3::UNIT_Z, Point::new(2.0, 3.0), Point::new(7.0, 11.0))]
#[case::mirrored(Vector3::new(0.0, 0.0, -1.0), Point::new(-2.0, 3.0), Point::new(-7.0, 11.0))]
#[case::tilted(Vector3::new(0.0, FRAC_1_SQRT_2, FRAC_1_SQRT_2), Point::new(-2.0, FRAC_1_SQRT_2), Point::new(-7.0, -7.0 * FRAC_1_SQRT_2))]
fn lightweight_polyline_projects_object_axes_and_elevation(#[case] normal: Vector3, #[case] start: Point, #[case] end: Point) -> Result<(), Failure> {
    let polyline = LwPolyline { normal, elevation: 4.0, ..LwPolyline::from_points(vec![Vector2::new(2.0, 3.0), Vector2::new(7.0, 11.0)]) };
    let mut doc = drawing(EntityType::LwPolyline(polyline))?;
    let path = only(stroke_paths(&mut doc, &PROJECTION)?).ok_or(Location::caller())?;
    let (got_start, got_end) = match path.elements() {
        [PathEl::MoveTo(first), PathEl::LineTo(last)] => Ok((first, last)),
        _ => Err(Location::caller()),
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
    let paths = [5.0_f64, 3.0, 1.0]
        .into_iter()
        .map(|half| {
            let vertices = [(-half, -half), (half, -half), (half, half), (-half, half)].into_iter().map(|(x, y)| Vector2::new(x, y)).collect();
            external_boundary([BoundaryEdge::Polyline(PolylineEdge::new(vertices, true))])
        })
        .collect();
    let mut doc = drawing(EntityType::Hatch(Box::new(Hatch { paths, style, ..Hatch::solid() })))?;
    let region = only(fill_regions(&mut doc, &PROJECTION)?).ok_or(Location::caller())?;
    assert_abs_diff_eq!(region.area(), want_area, epsilon = 1.0e-4);
    Ok(())
}

#[test]
fn hatch_supports_line_circular_elliptic_and_spline_boundary_edges() -> Result<(), Failure> {
    let paths = vec![
        external_boundary([BoundaryEdge::CircularArc(CircularArcEdge { center: Vector2::ZERO, radius: 5.0, start_angle: 0.0, end_angle: 2.0 * PI, counter_clockwise: true })]),
        external_boundary([BoundaryEdge::EllipticArc(EllipticArcEdge {
            center: Vector2::new(20.0, 0.0),
            major_axis_endpoint: Vector2::new(4.0, 0.0),
            minor_axis_ratio: 0.5,
            start_angle: 0.0,
            end_angle: 2.0 * PI,
            counter_clockwise: true,
        })]),
        external_boundary([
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
        ]),
    ];
    let mut doc = drawing(EntityType::Hatch(Box::new(Hatch { paths, ..Hatch::solid() })))?;
    let region = only(fill_regions(&mut doc, &CURVE_PROJECTION)?).ok_or(Location::caller())?;
    let want = 33.0_f64.mul_add(PI, 8.0);
    assert_abs_diff_eq!(region.area(), want, epsilon = 0.05);
    Ok(())
}

#[rstest]
#[case::counterclockwise(0.0, FRAC_PI_2, true)]
#[case::clockwise(FRAC_PI_2, 0.0, false)]
fn elliptic_hatch_arc_orientation_preserves_the_quarter_sector(#[case] start_angle: f64, #[case] end_angle: f64, #[case] counter_clockwise: bool) -> Result<(), Failure> {
    let boundary = external_boundary([BoundaryEdge::EllipticArc(EllipticArcEdge {
        center: Vector2::ZERO,
        major_axis_endpoint: Vector2::new(4.0, 0.0),
        minor_axis_ratio: 0.5,
        start_angle,
        end_angle,
        counter_clockwise,
    })]);
    let mut doc = drawing(EntityType::Hatch(Box::new(Hatch { paths: vec![boundary], ..Hatch::solid() })))?;
    let region = fill_regions(&mut doc, &Projection { tolerance: as_const!(StrictlyPositiveFinite, 1.0e-5), .. })?.next().ok_or(Location::caller())?;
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
    let poles = [Vector3::ZERO, Vector3::new(x1, y1, 0.0), Vector3::new(x2, y2, 0.0), Vector3::new(10.0, 0.0, 0.0)];
    let inserted = iter::once(poles[0]).chain(poles.array_windows().map(|&[left, right]| left * (1.0 - knot) + right * knot)).chain(iter::once(poles[3])).collect();
    let projected = |spline| {
        let mut doc = drawing(EntityType::Spline(spline))?;
        only(stroke_paths(&mut doc, &CURVE_PROJECTION)?).ok_or(Failure::Missing(Location::caller()))
    };
    let pa = projected(Spline::from_control_points(3, poles.to_vec()))?;
    let pb = projected(Spline { knots: vec![0.0, 0.0, 0.0, 0.0, knot, 1.0, 1.0, 1.0, 1.0], control_points: inserted, ..Spline::new() })?;
    let (len_a, len_b) = (pa.perimeter(1.0e-6), pb.perimeter(1.0e-6));
    prop_assert!((len_a - len_b).abs() <= 1.0e-3, "len_a={} len_b={}", len_a, len_b);
    let bb_a = pa.bounding_box();
    let bb_b = pb.bounding_box();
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
    [rational_quadratic(poles.to_vec(), weights.to_vec()), Spline {
        knots: vec![0.0, 0.0, 0.0, knot, 1.0, 1.0, 1.0],
        ..rational_quadratic(vec![poles[0], middle_left, middle_right, poles[2]], vec![weights[0], left_weight, right_weight, weights[2]])
    }]
    .into_iter()
    .try_for_each(|spline| {
        let mut doc = drawing(EntityType::Spline(spline))?;
        let path = only(stroke_paths(&mut doc, &CURVE_PROJECTION)?).ok_or_else(|| TestCaseError::fail("one rational spline expected"))?;
        (0..=32).map(|index| f64::from(index) / 32.0).try_for_each(|parameter| {
            let basis = [(1.0 - parameter).powi(2), 2.0 * parameter * (1.0 - parameter) * weight, 0.5 * parameter.powi(2)];
            let numerator = iter::zip(poles, basis).fold(Vector3::ZERO, |sum, (pole, basis)| sum + pole * basis);
            let want = numerator / basis.into_iter().sum::<f64>();
            let distance = path_distance(&path, Point::new(want.x, want.y));
            prop_assert!(distance <= 1.0e-4, "curve misses the Bernstein point {want:?} by {distance} at {parameter}");
            Ok(())
        })
    })?;
}
