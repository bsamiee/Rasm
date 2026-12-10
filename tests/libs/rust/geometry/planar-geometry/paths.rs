use approx::assert_abs_diff_eq;
use itertools::Either;
use nalgebra::Point2;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, property_test};
use rasm_planar_geometry::{Closure, Polyline, Region, clearance, closest, intersections, pieces, slice, station};
use typed_floats::tf64::NonNaNFinite;

use crate::{Failure, circle, rect, tol};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn closest_and_station_are_mutually_consistent_on_arcs_and_segments() -> Result<(), Failure> {
    let eps = tol(1e-7)?;
    let ring = circle(Point2::new(0.0, 0.0), 2.0, eps)?;
    let probe = Point2::new(4.0, 3.0);
    let near = closest(&ring, probe, eps);
    let roundtrip = station(&ring, NonNaNFinite::try_from(near.lengths[0])?, eps);
    assert_abs_diff_eq!((near.point - roundtrip.point).norm(), 0.0, epsilon = 1e-8);
    assert_abs_diff_eq!(near.point.coords.norm(), 2.0, epsilon = 1e-8);
    assert_abs_diff_eq!(near.point.coords.dot(&near.tangents[0].into_inner()), 0.0, epsilon = 1e-8);
    Ok(())
}

#[test]
fn intersections_reports_crossings_and_overlaps_sorted_along_left() -> Result<(), Failure> {
    let eps = tol(1e-7)?;
    let horizontal = Polyline::<{ Closure::Open }>::new([(Point2::new(0.0, 0.0), 0.0), (Point2::new(10.0, 0.0), 0.0)], eps)?;
    let zigzag = Polyline::<{ Closure::Open }>::new(
        [
            (Point2::new(2.0, -1.0), 0.0),
            (Point2::new(2.0, 1.0), 0.0),
            (Point2::new(5.0, 0.0), 0.0),
            (Point2::new(8.0, 0.0), 0.0),
        ],
        eps,
    )?;
    let found = intersections(&horizontal, &zigzag, eps);
    assert_eq!(found.len(), 2);
    assert!(matches!(found[0], Either::Left(hit) if (hit.lengths[0] - 2.0).abs() < 1e-7));
    assert!(matches!(found[1], Either::Right([start, end]) if (start.lengths[0] - 5.0).abs() < 1e-7 && (end.lengths[0] - 8.0).abs() < 1e-7));
    Ok(())
}

#[test]
fn slice_supports_open_reversal_and_closed_wraparound() -> Result<(), Failure> {
    let eps = tol(1e-7)?;
    let line = Polyline::<{ Closure::Open }>::new([(Point2::new(0.0, 0.0), 0.0), (Point2::new(10.0, 0.0), 0.0)], eps)?;
    let reversed = slice(&line, [NonNaNFinite::try_from(7.0)?, NonNaNFinite::try_from(2.0)?], eps)?.ok_or(Failure::Missing("reversed slice"))?;
    let pts = reversed.points(tol(1e-3)?)?;
    assert_abs_diff_eq!((pts[0] - Point2::new(7.0, 0.0)).norm(), 0.0, epsilon = 1e-8);
    assert_abs_diff_eq!((pts[pts.len() - 1] - Point2::new(2.0, 0.0)).norm(), 0.0, epsilon = 1e-8);

    let square = rect(0.0, 0.0, 2.0, 2.0, eps)?;
    let wrapped = slice(&square, [NonNaNFinite::try_from(7.0)?, NonNaNFinite::try_from(1.0)?], eps)?.ok_or(Failure::Missing("wrapped slice"))?;
    assert_abs_diff_eq!(*wrapped.as_ref().lengths.last(), 2.0, epsilon = 1e-8);
    Ok(())
}

#[test]
fn clearance_keeps_negative_sign_inside_tolerance_band_and_handles_holes_and_nan() -> Result<(), Failure> {
    let eps = tol(1e-7)?;
    let outer = rect(0.0, 0.0, 10.0, 10.0, eps)?;
    let hole = rect(4.0, 4.0, 6.0, 6.0, eps)?;
    let plate = Region::new([(outer, vec![hole])], eps)?;
    let wide_tol = tol(0.2)?;

    let interior_near_edge = clearance(&plate, Point2::new(0.05, 5.0), wide_tol).ok_or(Failure::Missing("interior near edge"))?;
    assert_abs_diff_eq!(interior_near_edge.distance, -0.05, epsilon = 1e-9);

    let exterior_near_edge = clearance(&plate, Point2::new(-0.05, 5.0), wide_tol).ok_or(Failure::Missing("exterior near edge"))?;
    assert_abs_diff_eq!(exterior_near_edge.distance, 0.05, epsilon = 1e-9);

    let inside_hole_near_wall = clearance(&plate, Point2::new(4.05, 5.0), wide_tol).ok_or(Failure::Missing("hole near wall"))?;
    assert_abs_diff_eq!(inside_hole_near_wall.distance, 0.05, epsilon = 1e-9);

    let plate_near_hole = clearance(&plate, Point2::new(3.95, 5.0), wide_tol).ok_or(Failure::Missing("plate near hole"))?;
    assert_abs_diff_eq!(plate_near_hole.distance, -0.05, epsilon = 1e-9);

    assert_eq!(clearance(&plate, Point2::new(f64::NAN, 5.0), wide_tol), None);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn pieces_conserves_total_polyline_length_across_holed_region(#[strategy = 0.5_f64..9.5] y_cut: f64) -> Result<(), TestCaseError> {
    let eps = tol(1e-7).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let outer = rect(0.0, 0.0, 10.0, 10.0, eps).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let hole = rect(3.0, 3.0, 7.0, 7.0, eps).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let plate = Region::new([(outer, vec![hole])], eps).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let line = Polyline::<{ Closure::Open }>::new([(Point2::new(-2.0, y_cut), 0.0), (Point2::new(12.0, y_cut), 0.0)], eps)
        .map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let split = pieces(&line, &plate, eps).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let total: f64 = split.iter().map(|(piece, _)| *piece.as_ref().lengths.last()).sum();
    prop_assert!((total - 14.0).abs() < 1e-7, "piece lengths sum to 14.0, got {total}");
    let inside_len: f64 = split.iter().filter(|(_, winding)| *winding == Some(1)).map(|(piece, _)| *piece.as_ref().lengths.last()).sum();
    let expected_inside = if (3.0..7.0).contains(&y_cut) { 6.0 } else { 10.0 };
    prop_assert!((inside_len - expected_inside).abs() < 1e-5, "inside length {inside_len} vs {expected_inside}");
    Ok(())
}
