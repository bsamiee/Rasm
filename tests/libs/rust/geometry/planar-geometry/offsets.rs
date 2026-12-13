use core::f64::consts::{FRAC_PI_2, PI};

use approx::assert_abs_diff_eq;
use cavalier_contours::polyline::{CoincidentSegmentBehavior, TouchingLoopBehavior};
use nalgebra::Point2;
use rasm_planar_geometry::{Closure, Polyline, Region, parallel, region};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};

use crate::fixtures::{EPSILON, Failure, circle, rect, region_area, total_length};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::inset(1.5, PI * 3.5 * 3.5)]
#[case::outset(-2.0, PI * 7.0 * 7.0)]
#[case::collapse_at_radius(5.0, 0.0)]
#[case::collapse_past_radius(6.5, 0.0)]
fn circle_region_offset_matches_exact_concentric_area(#[case] distance: f64, #[case] expected_area: f64) -> Result<(), Failure> {
    let disk = Region::from(circle(Point2::origin(), 5.0, EPSILON)?);
    let offset = region(&disk, NonNaNFinite::try_from(distance)?, EPSILON)?;
    assert_abs_diff_eq!(region_area(&offset), expected_area, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn holed_square_inset_shrinks_outer_and_expands_hole() -> Result<(), Failure> {
    let outer = rect(-5.0, -5.0, 5.0, 5.0, EPSILON)?;
    let hole = rect(-1.0, -1.0, 1.0, 1.0, EPSILON)?;
    let plate = Region::new([(outer, vec![hole])], EPSILON)?;
    let inset = region(&plate, NonNaNFinite::try_from(0.5)?, EPSILON)?;
    let expanded_hole = (4.0 - PI).mul_add(-0.25, 9.0);
    assert_abs_diff_eq!(region_area(&inset), 81.0 - expanded_hole, epsilon = 1.0e-6);
    Ok(())
}

#[rstest]
#[case::inside_corner(1.25, 7.5, 4.75)]
#[case::outside_corner(-1.25, 1.25_f64.mul_add(FRAC_PI_2, 10.0), 7.25)]
fn parallel_open_polyline_offset_has_analytic_length_and_endpoints(#[case] distance: f64, #[case] length: f64, #[case] end_x: f64) -> Result<(), Failure> {
    let path = Polyline::<{ Closure::Open }>::new([(Point2::new(0.0, 0.0), 0.0), (Point2::new(6.0, 0.0), 0.0), (Point2::new(6.0, 4.0), 0.0)], EPSILON)?;
    let offsets = parallel(&path, NonNaNFinite::try_from(distance)?, EPSILON, TouchingLoopBehavior::Separate, CoincidentSegmentBehavior::Preserve)?;
    assert_eq!(offsets.len(), 1);
    let points = offsets[0].points(as_const!(StrictlyPositiveFinite, 1.0e-3))?;
    assert_abs_diff_eq!((points[0] - Point2::new(0.0, distance)).norm(), 0.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!((points[points.len() - 1] - Point2::new(end_x, 4.0)).norm(), 0.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(total_length(&offsets[0]), length, epsilon = 1.0e-7);
    Ok(())
}
