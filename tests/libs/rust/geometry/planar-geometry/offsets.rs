use core::f64::consts::PI;

use approx::assert_abs_diff_eq;
use cavalier_contours::polyline::{CoincidentSegmentBehavior, TouchingLoopBehavior};
use nalgebra::Point2;
use rasm_planar_geometry::{Closure, Polyline, Region, closest, parallel, region};
use rstest::rstest;
use typed_floats::tf64::NonNaNFinite;

use crate::{Failure, circle, rect, region_area, tol};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::inset(1.5, PI * 3.5 * 3.5)]
#[case::outset(-2.0, PI * 7.0 * 7.0)]
#[case::collapse_at_radius(5.0, 0.0)]
#[case::collapse_past_radius(6.5, 0.0)]
fn circle_region_offset_matches_exact_concentric_area(#[case] distance: f64, #[case] expected_area: f64) -> Result<(), Failure> {
    let eps = tol(1e-7)?;
    let disk = Region::from(circle(Point2::origin(), 5.0, eps)?);
    let offset = region(&disk, NonNaNFinite::try_from(distance)?, eps)?;
    assert_abs_diff_eq!(region_area(&offset), expected_area, epsilon = 1e-6);
    Ok(())
}

#[test]
fn holed_square_inset_shrinks_outer_and_expands_hole() -> Result<(), Failure> {
    let eps = tol(1e-7)?;
    let outer = rect(-5.0, -5.0, 5.0, 5.0, eps)?;
    let hole = rect(-1.0, -1.0, 1.0, 1.0, eps)?;
    let plate = Region::new([(outer, vec![hole])], eps)?;
    let inset = region(&plate, NonNaNFinite::try_from(0.5)?, eps)?;
    assert_abs_diff_eq!(region_area(&inset), 9.0 * 9.0 - 3.0 * 3.0, epsilon = 1e-6);
    Ok(())
}

#[rstest]
#[case::left_offset(1.25)]
#[case::right_offset(-1.25)]
fn parallel_open_polyline_offset_maintains_perpendicular_distance(#[case] distance: f64) -> Result<(), Failure> {
    let eps = tol(1e-7)?;
    let path = Polyline::<{ Closure::Open }>::new([(Point2::new(0.0, 0.0), 0.0), (Point2::new(6.0, 0.0), 0.0), (Point2::new(6.0, 4.0), 0.0)], eps)?;
    let offsets = parallel(&path, NonNaNFinite::try_from(distance)?, eps, TouchingLoopBehavior::Separate, CoincidentSegmentBehavior::Preserve)?;
    assert_eq!(offsets.len(), 1);
    for point in offsets[0].points(tol(1e-3)?)? {
        let near = closest(&path, point, eps);
        assert_abs_diff_eq!((near.point - point).norm(), distance.abs(), epsilon = 1e-6);
    }
    Ok(())
}
