use core::assert_matches;
use core::f64::consts::PI;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use itertools::Either;
use nalgebra::{Point2, Vector2, distance};
use proptest::strategy::Just;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_oneof, property_test};
use rasm_planar_geometry::paths::{Closure, clearance, closest, intersections, pieces, slice, station};
use rasm_planar_geometry::{PlanarError, Region};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::NonNaNFinite;

use crate::errors::Failure;
use crate::fixtures::{EPSILON, circle, linear, rect};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn holed_square_cut_lengths(y: f64) -> Result<(f64, [f64; 3]), PlanarError> {
    let plate = Region::new([(rect(0.0, 0.0, 10.0, 10.0)?, [rect(3.0, 3.0, 7.0, 7.0)?])], EPSILON)?;
    let line = linear::<{ Closure::Open }>([(-2.0, y), (12.0, y)], EPSILON)?;
    Ok(pieces(&line, &plate, EPSILON)?.into_iter().fold((0.0, [0.0; 3]), |(total, [inside, wall, outside]), (piece, winding)| {
        let length = piece.length();
        let lengths = match winding {
            Some(1) => [inside + length, wall, outside],
            None => [inside, wall + length, outside],
            Some(0) => [inside, wall, outside + length],
            Some(_) => [inside, wall, outside],
        };
        (total + length, lengths)
    }))
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CURVES]

#[test]
fn closest_and_station_match_the_analytic_circle_projection() -> Result<(), Failure> {
    let ring = circle(Point2::origin(), 2.0)?;
    let probe = Point2::new(4.0, 3.0);
    let near = closest(&ring, probe, EPSILON);
    let roundtrip = station(&ring, NonNaNFinite::try_from(near.lengths[0])?);
    let expected = Point2::new(1.6, 1.2);
    assert_abs_diff_eq!([near.point, roundtrip.point].map(|point| distance(&point, &expected)), [0.0; 2], epsilon = 1.0e-8);
    assert_abs_diff_eq!(near.lengths[0], 2.0 * (PI + 3.0_f64.atan2(4.0)), epsilon = 1.0e-8);
    assert_abs_diff_eq!((near.tangents[0].into_inner() - Vector2::new(-0.6, 0.8)).norm(), 0.0, epsilon = 1.0e-8);
    Ok(())
}

#[rstest]
#[case::exact_cycle(as_const!(NonNaNFinite, 8.0), 0.0, Point2::origin())]
#[case::tiny_negative(as_const!(NonNaNFinite, -f64::EPSILON / 8.0), 0.0, Point2::origin())]
#[case::negative_wrap(as_const!(NonNaNFinite, -1.0), 7.0, Point2::new(0.0, 1.0))]
#[case::multiple_cycles(as_const!(NonNaNFinite, 19.0), 3.0, Point2::new(2.0, 1.0))]
fn closed_station_returns_canonical_arc_length(#[case] length: NonNaNFinite, #[case] represented: f64, #[case] point: Point2<f64>) -> Result<(), PlanarError> {
    let square = rect(0.0, 0.0, 2.0, 2.0)?;
    let found = station(&square, length);
    assert_eq!(found.lengths, [represented]);
    assert_abs_diff_eq!((found.point - point).norm(), 0.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn intersections_reports_crossings_and_overlaps_sorted_along_left() -> Result<(), PlanarError> {
    let horizontal = linear::<{ Closure::Open }>([(0.0, 0.0), (10.0, 0.0)], EPSILON)?;
    let zigzag = linear::<{ Closure::Open }>([(2.0, -1.0), (2.0, 1.0), (5.0, 0.0), (8.0, 0.0)], EPSILON)?;
    let found = intersections(&horizontal, &zigzag, EPSILON);
    assert_matches!(found.as_slice(), [Either::Left(hit), Either::Right([start, end])]
        if distance(&hit.point, &Point2::new(2.0, 0.0)) < EPSILON.get()
            && (hit.lengths[0] - 2.0).abs() < EPSILON.get()
            && (hit.lengths[1] - 1.0).abs() < EPSILON.get()
            && (start.lengths[0] - 5.0).abs() < EPSILON.get()
            && (end.lengths[0] - 8.0).abs() < EPSILON.get());
    Ok(())
}

#[test]
fn closed_slice_wraps_past_the_seam() -> Result<(), Failure> {
    let square = rect(0.0, 0.0, 2.0, 2.0)?;
    let wrapped = slice(&square, [as_const!(NonNaNFinite, 7.0), as_const!(NonNaNFinite, 1.0)], EPSILON)?.ok_or(Location::caller())?;
    assert_abs_diff_eq!(wrapped.length(), 2.0, epsilon = 1.0e-8);
    assert_eq!(wrapped.points(EPSILON)?, vec![Point2::new(0.0, 1.0), Point2::origin(), Point2::new(1.0, 0.0)]);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(48))]
fn reversed_open_slice_matches_interval_endpoints_and_length(#[strategy = 0.1_f64..4.9] low: f64, #[strategy = 5.1_f64..9.9] high: f64) {
    let line = linear::<{ Closure::Open }>([(0.0, 0.0), (10.0, 0.0)], EPSILON)?;
    let lengths = [NonNaNFinite::try_from(high)?, NonNaNFinite::try_from(low)?];
    let reversed = slice(&line, lengths, EPSILON)?.ok_or_else(|| TestCaseError::fail(format!("missing reversed slice for {low}..{high}")))?;
    let points = reversed.points(EPSILON)?;
    prop_assert!(matches!(&points, [first, .., last] if distance(first, &Point2::new(high, 0.0)) < 1.0e-9 && distance(last, &Point2::new(low, 0.0)) < 1.0e-9), "{low}..{high}: {points:?}");
    prop_assert!((reversed.length() - (high - low)).abs() < 1.0e-9, "incorrect length for reversed {low}..{high}");
}

// --- [REGIONS]

#[rstest]
#[case::inside_near_outer(0.05, -0.05, 0.0, Vector2::new(0.0, -1.0))]
#[case::outside_near_outer(-0.05, 0.05, 0.0, Vector2::new(0.0, -1.0))]
#[case::inside_hole(4.05, 0.05, 4.0, Vector2::new(0.0, 1.0))]
#[case::outside_hole(3.95, -0.05, 4.0, Vector2::new(0.0, 1.0))]
#[case::on_wall(4.0, 0.0, 4.0, Vector2::new(0.0, 1.0))]
#[case::interior(1.5, -1.5, 0.0, Vector2::new(0.0, -1.0))]
fn clearance_preserves_signed_nearest_boundary_inside_tolerance(#[case] x: f64, #[case] distance: f64, #[case] wall: f64, #[case] tangent: Vector2<f64>) -> Result<(), Failure> {
    let plate = Region::new([(rect(0.0, 0.0, 10.0, 10.0)?, [rect(4.0, 4.0, 6.0, 6.0)?])], EPSILON)?;
    let found = clearance(&plate, Point2::new(x, 5.0), as_const!(StrictlyPositiveFinite, 0.2)).ok_or(Location::caller())?;
    assert_abs_diff_eq!(found.distance, distance, epsilon = 1.0e-9);
    assert_abs_diff_eq!((found.point - Point2::new(wall, 5.0)).norm(), 0.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!((found.tangent.into_inner() - tangent).norm(), 0.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn non_finite_clearance_is_undefined() -> Result<(), PlanarError> {
    let plate = Region::from(rect(0.0, 0.0, 10.0, 10.0)?);
    assert_eq!(clearance(&plate, Point2::new(f64::NAN, 5.0), EPSILON), None);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn pieces_conserves_total_polyline_length_across_holed_region(
    #[strategy = prop_oneof![(0.5_f64..2.9, Just(10.0)), (3.1_f64..6.9, Just(6.0)), (7.1_f64..9.5, Just(10.0))]] (y_cut, expected_inside): (f64, f64),
) {
    let (total, [inside, ..]) = holed_square_cut_lengths(y_cut)?;
    prop_assert!((total - 14.0).abs() < 1.0e-7, "piece lengths sum to 14.0, got {total}");
    prop_assert!((inside - expected_inside).abs() < 1.0e-5, "inside length {inside} vs {expected_inside}");
}

#[rstest]
#[case::lower_wall(3.0)]
#[case::upper_wall(7.0)]
fn pieces_labels_overlapping_boundary_as_indeterminate(#[case] y_cut: f64) -> Result<(), PlanarError> {
    let (_, lengths) = holed_square_cut_lengths(y_cut)?;
    assert_abs_diff_eq!(lengths, [6.0, 4.0, 4.0], epsilon = 1.0e-8);
    Ok(())
}
