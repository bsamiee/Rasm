use std::assert_matches;
use std::f64::consts::{FRAC_1_SQRT_2, FRAC_PI_2, PI};

use acadrust::entities::{
    BoundaryEdge, BoundaryPath, BoundaryPathFlags, CircularArcEdge, Ellipse, EllipticArcEdge, EntityType, Face3D, Hatch, HatchStyleType, InvisibleEdgeFlags, LineEdge, LwPolyline, LwVertex,
    PolylineEdge, Solid, Spline, SplineEdge, SplineFlags,
};
use acadrust::{Vector2, Vector3};
use approx::assert_abs_diff_eq;
use kurbo::{ParamCurveArclen as _, PathEl, Point, Shape as _};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::Element;
use rasm_dwg::linework::{Projection, layers};
use rasm_dwg::{CadError, Refusal};
use rstest::rstest;

use crate::{Failure, mm_doc, projection, tol};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn stroke_paths(doc: &mut acadrust::CadDocument, proj: &Projection) -> Result<Vec<kurbo::BezPath>, Failure> {
    let (_, out) = layers(doc, proj)?;
    Ok(out
        .into_iter()
        .flat_map(|layer| layer.elements)
        .filter_map(|el| match el {
            Element::Stroke { path, .. } => Some(path.into_inner()),
            _ => None,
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
            _ => None,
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
    let tolerance = 1e-4;
    let paths = stroke_paths(&mut doc, &Projection { tolerance: tol(tolerance)?, .. })?;
    assert_eq!(paths.len(), 1);
    let points: Vec<Point> = paths[0].elements().iter().filter_map(PathEl::end_point).collect();
    assert!(points.len() >= 4, "quarter circle must subdivide smoothly");
    assert_abs_diff_eq!(points[0].x, 1.0, epsilon = 1e-12);
    assert_abs_diff_eq!(points[0].y, 0.0, epsilon = 1e-12);
    let last = *points.last().ok_or(Failure::Missing("last point"))?;
    assert_abs_diff_eq!(last.x, 0.0, epsilon = 1e-12);
    assert_abs_diff_eq!(last.y, 1.0, epsilon = 1e-12);
    for p in &points {
        assert_abs_diff_eq!(p.to_vec2().hypot(), 1.0, epsilon = 2.0 * tolerance);
    }
    Ok(())
}

#[rstest]
#[case::overflowing_cartesian_ratio(
    vec![Vector3::new(1e308, 0.0, 0.0), Vector3::new(1e308, 1e308, 0.0), Vector3::new(0.0, 1e308, 0.0)],
    vec![1e308, 1e-308, 1e308]
)]
#[case::extreme_weight_disparity(
    vec![Vector3::new(0.0, 0.0, 0.0), Vector3::new(1.0, 1.0, 0.0), Vector3::new(2.0, 0.0, 0.0)],
    vec![1e-308, 1.0, 1e-308]
)]
#[case::huge_coords_tiny_middle_weight(
    vec![Vector3::new(1e308, 0.0, 0.0), Vector3::new(0.0, 1e308, 0.0), Vector3::new(-1e308, 0.0, 0.0)],
    vec![1e-308, 1e308, 1e-308]
)]
fn extreme_rational_nurbs_weights_terminate_without_infinite_loop_or_nan(#[case] control_points: Vec<Vector3>, #[case] weights: Vec<f64>) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let spline = Spline {
        degree: 2,
        flags: SplineFlags { rational: true, planar: true, ..SplineFlags::new() },
        knots: vec![0.0, 0.0, 0.0, 1.0, 1.0, 1.0],
        control_points,
        weights,
        ..Spline::new()
    };
    doc.add_entity(EntityType::Spline(spline))?;
    match layers(&mut doc, &projection()?) {
        Ok((_, out)) => {
            for layer in out {
                for el in layer.elements {
                    if let Element::Stroke { path, .. } = el {
                        assert!(path.into_inner().elements().iter().filter_map(PathEl::end_point).all(Point::is_finite));
                    }
                }
            }
        }
        Err(errors) => {
            assert_matches!(errors.first(), CadError::Refused { reason: Refusal::Unsupported, .. } | CadError::Geometry { .. });
        }
    }
    Ok(())
}

#[test]
fn degenerate_zero_axis_ellipse_does_not_divide_by_zero() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let ellipse = Ellipse {
        center: Vector3::new(1.0, 2.0, 0.0),
        major_axis: Vector3::ZERO,
        minor_axis_ratio: 0.5,
        start_parameter: 0.0,
        end_parameter: PI,
        normal: Vector3::UNIT_Z,
        ..Ellipse::new()
    };
    doc.add_entity(EntityType::Ellipse(ellipse))?;
    let paths = stroke_paths(&mut doc, &projection()?)?;
    assert!(paths.is_empty(), "zero-axis ellipse must produce no NaN stroke");
    Ok(())
}

#[test]
fn face3d_with_all_edges_invisible_produces_empty_output_without_error() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let mut face = Face3D::new(Vector3::new(0.0, 0.0, 0.0), Vector3::new(10.0, 0.0, 0.0), Vector3::new(10.0, 10.0, 0.0), Vector3::new(0.0, 10.0, 0.0));
    face.invisible_edges = InvisibleEdgeFlags::from_bits(1 | 2 | 4 | 8);
    doc.add_entity(EntityType::Face3D(face))?;
    let paths = stroke_paths(&mut doc, &projection()?)?;
    assert!(paths.is_empty(), "all-invisible Face3D must emit no geometry and no error");
    Ok(())
}

#[test]
fn solid_reorders_corners_1_2_4_3_into_convex_unit_square() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let solid = Solid::new(Vector3::new(0.0, 0.0, 0.0), Vector3::new(10.0, 0.0, 0.0), Vector3::new(0.0, 10.0, 0.0), Vector3::new(10.0, 10.0, 0.0));
    doc.add_entity(EntityType::Solid(solid))?;
    let areas = fill_areas(&mut doc, &projection()?)?;
    assert_eq!(areas.len(), 1);
    assert_abs_diff_eq!(areas[0], 100.0, epsilon = 1e-6);
    Ok(())
}

#[rstest]
#[case::semicircle_ccw(1.0, PI)]
#[case::semicircle_cw(-1.0, PI)]
#[case::quarter_ccw(2.0_f64.sqrt() - 1.0, FRAC_PI_2 * 2.0_f64.sqrt())]
#[case::major_arc(2.0, 2.5 * (2.0 * (2.0_f64).atan()))]
#[case::straight(0.0, 2.0)]
fn lwpolyline_bulge_arc_length_matches_analytical_formula(#[case] bulge: f64, #[case] want_len: f64) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let polyline = LwPolyline {
        vertices: vec![LwVertex::with_bulge(Vector2::new(-1.0, 0.0), bulge), LwVertex::new(Vector2::new(1.0, 0.0))],
        is_closed: false,
        ..LwPolyline::new()
    };
    doc.add_entity(EntityType::LwPolyline(polyline))?;
    let paths = stroke_paths(&mut doc, &Projection { tolerance: tol(1e-5)?, .. })?;
    assert_eq!(paths.len(), 1);
    let got_len: f64 = paths[0].segments().map(|seg| seg.arclen(1e-7)).sum();
    assert_abs_diff_eq!(got_len, want_len, epsilon = 1e-3);
    Ok(())
}

#[test]
fn tapered_lwpolyline_ribbon_matches_trapezoid_area_and_survives_zero_span() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let mut v0 = LwVertex::new(Vector2::new(0.0, 0.0));
    v0.start_width = 2.0;
    v0.end_width = 6.0;
    let mut v1 = LwVertex::new(Vector2::new(10.0, 0.0));
    v1.start_width = 6.0;
    v1.end_width = 6.0;
    let v2 = LwVertex::new(Vector2::new(10.0 + 1e-320, 0.0));
    doc.add_entity(EntityType::LwPolyline(LwPolyline { vertices: vec![v0, v1, v2], is_closed: false, ..LwPolyline::new() }))?;
    let areas = fill_areas(&mut doc, &projection()?)?;
    assert_eq!(areas.len(), 1);
    assert_abs_diff_eq!(areas[0], 40.0, epsilon = 1e-2);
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
    let areas = fill_areas(&mut doc, &projection()?)?;
    assert_eq!(areas.len(), 1);
    assert_abs_diff_eq!(areas[0], want_area, epsilon = 1e-4);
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
    let areas = fill_areas(&mut doc, &Projection { tolerance: tol(1e-4)?, .. })?;
    assert_eq!(areas.len(), 1);
    let want = PI * 25.0 + PI * 4.0 * 2.0 + 8.0;
    assert_abs_diff_eq!(areas[0], want, epsilon = 0.05);
    Ok(())
}

#[property_test]
fn nurbs_knot_insertion_preserves_curve_geometry(
    #[strategy = 0.1_f64..0.9] u: f64,
    #[strategy = -20.0_f64..20.0] x1: f64,
    #[strategy = -20.0_f64..20.0] y1: f64,
    #[strategy = -20.0_f64..20.0] x2: f64,
    #[strategy = -20.0_f64..20.0] y2: f64,
) {
    let p = [Vector3::new(0.0, 0.0, 0.0), Vector3::new(x1, y1, 0.0), Vector3::new(x2, y2, 0.0), Vector3::new(10.0, 0.0, 0.0)];
    let q0 = p[0];
    let q1 = p[0] * (1.0 - u) + p[1] * u;
    let q2 = p[1] * (1.0 - u) + p[2] * u;
    let q3 = p[2] * (1.0 - u) + p[3] * u;
    let q4 = p[3];
    let mut doc_a = mm_doc();
    doc_a
        .add_entity(EntityType::Spline(Spline { degree: 3, knots: vec![0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0], control_points: p.to_vec(), ..Spline::new() }))
        .map_err(|e| TestCaseError::fail(e.to_string()))?;
    let mut doc_b = mm_doc();
    doc_b
        .add_entity(EntityType::Spline(Spline { degree: 3, knots: vec![0.0, 0.0, 0.0, 0.0, u, 1.0, 1.0, 1.0, 1.0], control_points: vec![q0, q1, q2, q3, q4], ..Spline::new() }))
        .map_err(|e| TestCaseError::fail(e.to_string()))?;
    let proj = Projection { tolerance: tol(1e-4).map_err(|e| TestCaseError::fail(e.to_string()))?, .. };
    let pa = stroke_paths(&mut doc_a, &proj).map_err(|e| TestCaseError::fail(e.to_string()))?;
    let pb = stroke_paths(&mut doc_b, &proj).map_err(|e| TestCaseError::fail(e.to_string()))?;
    prop_assert_eq!(pa.len(), 1);
    prop_assert_eq!(pb.len(), 1);
    let len_a: f64 = pa[0].segments().map(|s| s.arclen(1e-6)).sum();
    let len_b: f64 = pb[0].segments().map(|s| s.arclen(1e-6)).sum();
    prop_assert!((len_a - len_b).abs() <= 1e-3, "len_a={} len_b={}", len_a, len_b);
    let bb_a = pa[0].bounding_box();
    let bb_b = pb[0].bounding_box();
    prop_assert!((bb_a.x0 - bb_b.x0).abs() <= 1e-3 && (bb_a.x1 - bb_b.x1).abs() <= 1e-3);
    prop_assert!((bb_a.y0 - bb_b.y0).abs() <= 1e-3 && (bb_a.y1 - bb_b.y1).abs() <= 1e-3);
}
