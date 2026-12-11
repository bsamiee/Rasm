use core::assert_matches;
use core::f64::consts::PI;

use approx::assert_abs_diff_eq;
use itertools::Either;
use nalgebra::{Point2, Vector2};
use proptest::{prop_assert, prop_oneof, property_test};
use rasm_planar_geometry::{Closure, Polyline, Region, clearance, closest, intersections, pieces, slice, station};
use rstest::rstest;
use typed_floats::tf64::NonNaNFinite;

use crate::fixtures::{Failure, Missing, circle, rect, tol, total_length};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn closest_and_station_match_the_analytic_circle_projection() -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let ring = circle(Point2::new(0.0, 0.0), 2.0, eps)?;
    let probe = Point2::new(4.0, 3.0);
    let near = closest(&ring, probe, eps);
    let roundtrip = station(&ring, NonNaNFinite::try_from(near.lengths[0])?, eps);
    let expected = Point2::new(1.6, 1.2);
    assert_abs_diff_eq!((near.point - expected).norm(), 0.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!((roundtrip.point - expected).norm(), 0.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(near.lengths[0], 2.0 * (PI + 3.0_f64.atan2(4.0)), epsilon = 1.0e-8);
    assert_abs_diff_eq!((near.tangents[0].into_inner() - Vector2::new(-0.6, 0.8)).norm(), 0.0, epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn intersections_reports_crossings_and_overlaps_sorted_along_left() -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let horizontal = Polyline::<{ Closure::Open }>::new([(Point2::new(0.0, 0.0), 0.0), (Point2::new(10.0, 0.0), 0.0)], eps)?;
    let zigzag = Polyline::<{ Closure::Open }>::new([(Point2::new(2.0, -1.0), 0.0), (Point2::new(2.0, 1.0), 0.0), (Point2::new(5.0, 0.0), 0.0), (Point2::new(8.0, 0.0), 0.0)], eps)?;
    let found = intersections(&horizontal, &zigzag, eps);
    assert_eq!(found.len(), 2);
    assert_matches!(found[0], Either::Left(hit) if (hit.point - Point2::new(2.0, 0.0)).norm() < 1e-7 && (hit.lengths[0] - 2.0).abs() < 1e-7 && (hit.lengths[1] - 1.0).abs() < 1e-7);
    assert_matches!(found[1], Either::Right([start, end]) if (start.lengths[0] - 5.0).abs() < 1e-7 && (end.lengths[0] - 8.0).abs() < 1e-7);
    Ok(())
}

#[test]
fn closed_slice_wraps_past_the_seam() -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let square = rect(0.0, 0.0, 2.0, 2.0, eps)?;
    let wrapped = slice(&square, [NonNaNFinite::try_from(7.0)?, NonNaNFinite::try_from(1.0)?], eps)?.ok_or(Failure::Missing(Missing::WrappedSlice))?;
    assert_abs_diff_eq!(total_length(&wrapped), 2.0, epsilon = 1.0e-8);
    assert_eq!(wrapped.points(eps)?, vec![Point2::new(0.0, 1.0), Point2::origin(), Point2::new(1.0, 0.0)]);
    Ok(())
}

#[rstest]
#[case::inside_near_outer(0.05, -0.05, 0.0, Vector2::new(0.0, -1.0))]
#[case::outside_near_outer(-0.05, 0.05, 0.0, Vector2::new(0.0, -1.0))]
#[case::inside_hole(4.05, 0.05, 4.0, Vector2::new(0.0, 1.0))]
#[case::outside_hole(3.95, -0.05, 4.0, Vector2::new(0.0, 1.0))]
#[case::on_wall(4.0, 0.0, 4.0, Vector2::new(0.0, 1.0))]
#[case::interior(1.5, -1.5, 0.0, Vector2::new(0.0, -1.0))]
fn clearance_preserves_signed_nearest_boundary_inside_tolerance(#[case] x: f64, #[case] distance: f64, #[case] wall: f64, #[case] tangent: Vector2<f64>) -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let outer = rect(0.0, 0.0, 10.0, 10.0, eps)?;
    let hole = rect(4.0, 4.0, 6.0, 6.0, eps)?;
    let plate = Region::new([(outer, vec![hole])], eps)?;
    let found = clearance(&plate, Point2::new(x, 5.0), tol(0.2)?).ok_or(Failure::Missing(Missing::ClearanceToWall))?;
    assert_abs_diff_eq!(found.distance, distance, epsilon = 1.0e-9);
    assert_abs_diff_eq!((found.point - Point2::new(wall, 5.0)).norm(), 0.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!((found.tangent.into_inner() - tangent).norm(), 0.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn non_finite_clearance_is_undefined() -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let plate = Region::from(rect(0.0, 0.0, 10.0, 10.0, eps)?);
    assert_eq!(clearance(&plate, Point2::new(f64::NAN, 5.0), eps), None);
    Ok(())
}

#[rstest]
#[case::exact_cycle(8.0, 0.0, Point2::origin())]
#[case::tiny_negative(-f64::EPSILON / 8.0, 0.0, Point2::origin())]
#[case::negative_wrap(-1.0, 7.0, Point2::new(0.0, 1.0))]
#[case::multiple_cycles(19.0, 3.0, Point2::new(2.0, 1.0))]
fn closed_station_returns_canonical_arc_length(#[case] length: f64, #[case] represented: f64, #[case] point: Point2<f64>) -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let square = rect(0.0, 0.0, 2.0, 2.0, eps)?;
    let found = station(&square, NonNaNFinite::try_from(length)?, eps);
    assert_eq!(found.lengths, [represented]);
    assert_abs_diff_eq!((found.point - point).norm(), 0.0, epsilon = 1.0e-9);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(48))]
fn reversed_open_slice_matches_interval_endpoints_and_length(#[strategy = 0.1_f64..4.9] low: f64, #[strategy = 5.1_f64..9.9] high: f64) {
    let eps = tol(1.0e-7)?;
    let line = Polyline::<{ Closure::Open }>::new([(Point2::origin(), 0.0), (Point2::new(10.0, 0.0), 0.0)], eps)?;
    let lengths = [NonNaNFinite::try_from(high)?, NonNaNFinite::try_from(low)?];
    let reversed = slice(&line, lengths, eps)?.ok_or(Failure::Missing(Missing::ReversedInterval))?;
    let points = reversed.points(eps)?;
    prop_assert!((points[0] - Point2::new(high, 0.0)).norm() < 1.0e-9 && (points[points.len() - 1] - Point2::new(low, 0.0)).norm() < 1.0e-9, "{low}..{high}: {points:?}");
    prop_assert!((total_length(&reversed) - (high - low)).abs() < 1.0e-9, "incorrect length for reversed {low}..{high}");
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn pieces_conserves_total_polyline_length_across_holed_region(#[strategy = prop_oneof![0.5_f64..2.9, 3.1_f64..6.9, 7.1_f64..9.5]] y_cut: f64) {
    let eps = tol(1.0e-7)?;
    let outer = rect(0.0, 0.0, 10.0, 10.0, eps)?;
    let hole = rect(3.0, 3.0, 7.0, 7.0, eps)?;
    let plate = Region::new([(outer, vec![hole])], eps)?;
    let line = Polyline::<{ Closure::Open }>::new([(Point2::new(-2.0, y_cut), 0.0), (Point2::new(12.0, y_cut), 0.0)], eps)?;
    let split = pieces(&line, &plate, eps)?;
    let total: f64 = split.iter().map(|(piece, _)| total_length(piece)).sum();
    prop_assert!((total - 14.0).abs() < 1.0e-7, "piece lengths sum to 14.0, got {total}");
    let inside_len: f64 = split.iter().filter(|(_, winding)| *winding == Some(1)).map(|(piece, _)| total_length(piece)).sum();
    let expected_inside = if (3.0..7.0).contains(&y_cut) { 6.0 } else { 10.0 };
    prop_assert!((inside_len - expected_inside).abs() < 1.0e-5, "inside length {inside_len} vs {expected_inside}");
}

#[rstest]
#[case::lower_wall(3.0)]
#[case::upper_wall(7.0)]
fn pieces_labels_overlapping_boundary_as_indeterminate(#[case] y_cut: f64) -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let plate = Region::new([(rect(0.0, 0.0, 10.0, 10.0, eps)?, [rect(3.0, 3.0, 7.0, 7.0, eps)?])], eps)?;
    let line = Polyline::<{ Closure::Open }>::new([(Point2::new(-2.0, y_cut), 0.0), (Point2::new(12.0, y_cut), 0.0)], eps)?;
    let sections = pieces(&line, &plate, eps)?;
    let lengths = [Some(1), None, Some(0)].map(|kind| sections.iter().filter(|(_, winding)| *winding == kind).map(|(piece, _)| total_length(piece)).sum::<f64>());
    assert_abs_diff_eq!(lengths, [6.0, 4.0, 4.0], epsilon = 1.0e-8);
    Ok(())
}
