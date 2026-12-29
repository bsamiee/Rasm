use core::assert_matches;
use core::f64::consts::{FRAC_PI_3, PI, TAU};

use approx::assert_abs_diff_eq;
use geo_types::LineString;
use itertools::Itertools as _;
use nalgebra::{Point2, Reflection2, Similarity2, Unit, Vector2, center, distance};
use rasm_planar_geometry::paths::{Closure, Polyline};
use rasm_planar_geometry::{Defect, PlanarError};
use rstest::rstest;
use typed_floats::as_const;

use crate::fixtures::{EPSILON, circle, linear};

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::nan_coord(&[(Point2::new(f64::NAN, 0.0), 0.0), (Point2::new(1.0, 0.0), 0.0)], Defect::NonFinite { vertex: 0 })]
#[case::inf_bulge(&[(Point2::origin(), 0.0), (Point2::new(1.0, 0.0), f64::INFINITY)], Defect::NonFinite { vertex: 1 })]
#[case::empty(&[], Defect::Collapsed)]
#[case::single_vertex(&[(Point2::origin(), 0.0)], Defect::Collapsed)]
#[case::collinear_closed(&[(Point2::origin(), 0.0), (Point2::new(1.0, 0.0), 0.0), (Point2::new(2.0, 0.0), 0.0)], Defect::Collapsed)]
fn closed_polyline_refuses_non_finite_and_collapsed_inputs(#[case] vertices: &[(Point2<f64>, f64)], #[case] expected: Defect) {
    let outcome = Polyline::<{ Closure::Closed }>::new(vertices.iter().copied(), EPSILON);
    assert_matches!(outcome, Err(PlanarError::Invalid { defect }) if defect == expected);
}

#[test]
fn self_intersecting_bowtie_is_refused_closed_and_accepted_open() -> Result<(), PlanarError> {
    let bowtie = [(0.0, 0.0), (4.0, 4.0), (4.0, 0.0), (0.0, 1.0)];
    let closed = linear::<{ Closure::Closed }>(bowtie, EPSILON);
    assert_matches!(closed, Err(PlanarError::Invalid { defect: Defect::SelfIntersecting { points } }) if matches!(points.as_ref(), [point] if (point - Point2::new(0.8, 0.8)).norm() < 1e-9));

    let open = linear::<{ Closure::Open }>(bowtie, EPSILON)?;
    let line = open.to_line_string(as_const!(StrictlyPositiveFinite, 1.0e-3))?;
    assert_eq!(line, bowtie.into_iter().collect::<LineString<_>>());
    Ok(())
}

#[test]
fn two_vertex_circle_matches_exact_circumference_area_and_flattening_tolerance() -> Result<(), PlanarError> {
    let origin = Point2::new(1.0, -2.0);
    let radius = 3.5;
    let ring = circle(origin, radius)?;
    assert_abs_diff_eq!(ring.length(), TAU * radius, epsilon = 1.0e-11);
    assert_abs_diff_eq!(ring.signed_area(), PI * radius * radius, epsilon = 1.0e-11);

    let flat_tol = as_const!(StrictlyPositiveFinite, 1.0e-3);
    let points = ring.points(flat_tol)?;
    points.iter().circular_array_windows().for_each(|[start, end]| {
        assert_abs_diff_eq!(distance(start, &origin), radius, epsilon = 1.0e-9);
        let sagitta = radius - distance(&center(start, end), &origin);
        assert!((0.0..=flat_tol.get() + 1.0e-9).contains(&sagitta), "chord {start:?}..{end:?} deviates from circle by {sagitta}");
    });

    let line = ring.to_line_string(flat_tol)?;
    assert!(line.is_closed());
    let rebuilt = Polyline::<{ Closure::Closed }>::from_line_string(&line, EPSILON)?;
    assert_abs_diff_eq!(rebuilt.signed_area(), PI * radius * radius, epsilon = 0.05);
    Ok(())
}

#[test]
fn transformed_scales_length_and_area_and_reflection_negates_bulge() -> Result<(), PlanarError> {
    let radius = 2.0;
    let ring = circle(Point2::origin(), radius)?;
    let similarity = Similarity2::new(Vector2::new(5.0, -3.0), FRAC_PI_3, 2.5);
    let mirror = Reflection2::new(Unit::new_normalize(Vector2::new(1.0, 1.0)), 0.0);
    let scaled_radius = radius * similarity.scaling();
    let area = PI * scaled_radius * scaled_radius;

    let scaled = ring.transformed(&similarity, None, EPSILON)?;
    assert_abs_diff_eq!(scaled.length(), TAU * scaled_radius, epsilon = 1.0e-10);
    assert_abs_diff_eq!(scaled.signed_area(), area, epsilon = 1.0e-9);

    let mirrored = ring.transformed(&similarity, Some(&mirror), EPSILON)?;
    assert_matches!(mirrored.vertices().next(), Some((_, bulge)) if (bulge + 1.0).abs() < 1.0e-12);
    assert_abs_diff_eq!(mirrored.signed_area(), -area, epsilon = 1.0e-9);
    Ok(())
}
