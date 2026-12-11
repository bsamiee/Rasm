use core::assert_matches;
use core::f64::consts::{FRAC_PI_3, PI, TAU};

use approx::assert_abs_diff_eq;
use cavalier_contours::polyline::PlineSource as _;
use cavalier_contours::shape_algorithms::IndexedPolyline;
use geo_types::LineString;
use itertools::Itertools as _;
use nalgebra::{Point2, Reflection2, Similarity2, Unit, Vector2};
use rasm_planar_geometry::{Closure, Defect, PlanarError, Polyline};
use rstest::rstest;

use crate::fixtures::{Failure, circle, tol, total_length};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn two_vertex_circle_matches_exact_circumference_area_and_flattening_tolerance() -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let radius = 3.5;
    let ring = circle(Point2::new(1.0, -2.0), radius, eps)?;
    assert_abs_diff_eq!(total_length(&ring), TAU * radius, epsilon = 1.0e-11);
    assert_abs_diff_eq!(AsRef::<IndexedPolyline<f64>>::as_ref(&ring).polyline.area(), PI * radius * radius, epsilon = 1.0e-11);

    let flat_tol = tol(1.0e-3)?;
    let points = ring.points(flat_tol)?;
    let center = Point2::new(1.0, -2.0);
    for (start, end) in points.iter().circular_tuple_windows() {
        assert_abs_diff_eq!((start - center).norm(), radius, epsilon = 1.0e-9);
        let sagitta = radius - ((start.coords + end.coords) / 2.0 - center.coords).norm();
        assert!((0.0..=flat_tol.get() + 1.0e-9).contains(&sagitta), "chord {start:?}..{end:?} deviates from circle by {sagitta}");
    }

    let line = ring.to_line_string(flat_tol)?;
    assert!(line.is_closed());
    let rebuilt = Polyline::<{ Closure::Closed }>::from_line_string(&line, eps)?;
    assert_abs_diff_eq!(AsRef::<IndexedPolyline<f64>>::as_ref(&rebuilt).polyline.area(), PI * radius * radius, epsilon = 0.05);
    Ok(())
}

#[test]
fn transformed_scales_length_and_area_and_reflection_negates_bulge() -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let ring = circle(Point2::new(0.0, 0.0), 2.0, eps)?;
    let similarity = Similarity2::new(Vector2::new(5.0, -3.0), FRAC_PI_3, 2.5);
    let mirror = Reflection2::new(Unit::new_normalize(Vector2::new(1.0, 1.0)), 0.0);

    let scaled = ring.transformed(&similarity, None, eps)?;
    assert_abs_diff_eq!(total_length(&scaled), TAU * 2.0 * 2.5, epsilon = 1.0e-10);
    assert_abs_diff_eq!(AsRef::<IndexedPolyline<f64>>::as_ref(&scaled).polyline.area(), PI * 4.0 * 6.25, epsilon = 1.0e-9);

    let mirrored = ring.transformed(&similarity, Some(&mirror), eps)?;
    assert_abs_diff_eq!(AsRef::<IndexedPolyline<f64>>::as_ref(&mirrored).polyline.at(0).bulge, -1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(AsRef::<IndexedPolyline<f64>>::as_ref(&mirrored).polyline.area(), -(PI * 4.0 * 6.25), epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::nan_coord(vec![(Point2::new(f64::NAN, 0.0), 0.0), (Point2::new(1.0, 0.0), 0.0)], Defect::NonFinite { vertex: 0 })]
#[case::inf_bulge(vec![(Point2::new(0.0, 0.0), 0.0), (Point2::new(1.0, 0.0), f64::INFINITY)], Defect::NonFinite { vertex: 1 })]
#[case::empty(vec![], Defect::Collapsed)]
#[case::single_vertex(vec![(Point2::new(0.0, 0.0), 0.0)], Defect::Collapsed)]
#[case::collinear_closed(vec![(Point2::new(0.0, 0.0), 0.0), (Point2::new(1.0, 0.0), 0.0), (Point2::new(2.0, 0.0), 0.0)], Defect::Collapsed)]
fn closed_polyline_refuses_non_finite_and_collapsed_inputs(#[case] vertices: Vec<(Point2<f64>, f64)>, #[case] expected: Defect) -> Result<(), Failure> {
    let outcome = Polyline::<{ Closure::Closed }>::new(vertices, tol(1.0e-7)?);
    assert_matches!(outcome, Err(PlanarError::Invalid { defect }) if defect == expected);
    Ok(())
}

#[test]
fn self_intersecting_bowtie_is_refused_closed_and_accepted_open() -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let bowtie = [(Point2::new(0.0, 0.0), 0.0), (Point2::new(4.0, 4.0), 0.0), (Point2::new(4.0, 0.0), 0.0), (Point2::new(0.0, 1.0), 0.0)];
    let closed = Polyline::<{ Closure::Closed }>::new(bowtie, eps);
    assert_matches!(closed, Err(PlanarError::Invalid { defect: Defect::SelfIntersecting { points } }) if points.len().get() == 1 && (points.first() - Point2::new(0.8, 0.8)).norm() < 1e-9);

    let open = Polyline::<{ Closure::Open }>::new(bowtie, eps)?;
    let line = open.to_line_string(tol(1.0e-3)?)?;
    assert_eq!(line, LineString::from(vec![(0.0, 0.0), (4.0, 4.0), (4.0, 0.0), (0.0, 1.0)]));
    Ok(())
}
