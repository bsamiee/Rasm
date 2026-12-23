use core::f64::consts::{FRAC_PI_2, PI};

use approx::assert_abs_diff_eq;
use cavalier_contours::polyline::{CoincidentSegmentBehavior, TouchingLoopBehavior};
use nalgebra::{Point2, distance};
use rasm_planar_geometry::offsets::{offset_region, parallel};
use rasm_planar_geometry::paths::Closure;
use rasm_planar_geometry::{PlanarError, Region};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::NonNaNFinite;

use crate::fixtures::{EPSILON, circle, linear, rect};

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::inset(as_const!(NonNaNFinite, 1.5), 3.5)]
#[case::outset(as_const!(NonNaNFinite, -2.0), 7.0)]
#[case::collapse_at_radius(as_const!(NonNaNFinite, 5.0), 0.0)]
#[case::collapse_past_radius(as_const!(NonNaNFinite, 6.5), 0.0)]
fn circle_region_offset_matches_exact_concentric_area(#[case] inset: NonNaNFinite, #[case] radius: f64) -> Result<(), PlanarError> {
    let disk = Region::from(circle(Point2::origin(), 5.0)?);
    let offset = offset_region(&disk, inset, EPSILON)?;
    assert_abs_diff_eq!(offset.area(), PI * radius * radius, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn holed_square_inset_shrinks_outer_and_expands_hole() -> Result<(), PlanarError> {
    let plate = Region::new([(rect(-5.0, -5.0, 5.0, 5.0)?, [rect(-1.0, -1.0, 1.0, 1.0)?])], EPSILON)?;
    let inset = offset_region(&plate, as_const!(NonNaNFinite, 0.5), EPSILON)?;
    let expanded_hole = (4.0 - PI).mul_add(-0.25, 9.0);
    assert_abs_diff_eq!(inset.area(), 81.0 - expanded_hole, epsilon = 1.0e-6);
    Ok(())
}

#[rstest]
#[case::inside_corner(as_const!(NonNaNFinite, 1.25), 7.5, 4.75)]
#[case::outside_corner(as_const!(NonNaNFinite, -1.25), 1.25_f64.mul_add(FRAC_PI_2, 10.0), 7.25)]
fn parallel_open_polyline_offset_has_analytic_length_and_endpoints(#[case] offset: NonNaNFinite, #[case] length: f64, #[case] end_x: f64) -> Result<(), PlanarError> {
    let path = linear::<{ Closure::Open }>([(0.0, 0.0), (6.0, 0.0), (6.0, 4.0)], EPSILON)?;
    let offsets = parallel(&path, offset, EPSILON, TouchingLoopBehavior::Separate, CoincidentSegmentBehavior::Preserve)?;
    assert_eq!(offsets.len(), 1);
    let points = offsets[0].points(as_const!(StrictlyPositiveFinite, 1.0e-3))?;
    let endpoints = [distance(&points[0], &Point2::new(0.0, offset.get())), distance(&points[points.len() - 1], &Point2::new(end_x, 4.0))];
    assert_abs_diff_eq!(endpoints, [0.0; 2], epsilon = 1.0e-8);
    assert_abs_diff_eq!(offsets[0].length(), length, epsilon = 1.0e-7);
    Ok(())
}
