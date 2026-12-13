use core::assert_matches;
use core::f64::consts::{FRAC_PI_3, PI};

use approx::assert_abs_diff_eq;
use cavalier_contours::polyline::BooleanOp;
use geo::Area;
use itertools::Itertools as _;
use nalgebra::{Point2, Reflection2, Similarity2, Unit, Vector2};
use proptest::{prop_assert, property_test};
use rasm_planar_geometry::{Closure, Defect, PlanarError, Polyline, Region, boolean, winding_number};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::fixtures::{EPSILON, Failure, circle, rect, region_area};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn vesica_piscis_arc_booleans_match_closed_form_areas() -> Result<(), Failure> {
    let left = circle(Point2::new(0.0, 0.0), 1.0, EPSILON)?;
    let right = circle(Point2::new(1.0, 0.0), 1.0, EPSILON)?;
    let lens = 2.0 * PI / 3.0 - 3.0_f64.sqrt() / 2.0;

    assert_abs_diff_eq!(region_area(&boolean(&left, &right, BooleanOp::And, EPSILON)?), lens, epsilon = 1.0e-8);
    assert_abs_diff_eq!(region_area(&boolean(&left, &right, BooleanOp::Or, EPSILON)?), 2.0_f64.mul_add(PI, -lens), epsilon = 1.0e-8);
    assert_abs_diff_eq!(region_area(&boolean(&left, &right, BooleanOp::Not, EPSILON)?), PI - lens, epsilon = 1.0e-8);
    assert_abs_diff_eq!(region_area(&boolean(&left, &right, BooleanOp::Xor, EPSILON)?), 2.0 * (PI - lens), epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn three_level_island_in_hole_region_preserves_nesting_and_winding_numbers() -> Result<(), Failure> {
    let outer = rect(-10.0, -10.0, 10.0, 10.0, EPSILON)?;
    let moat = rect(-6.0, -6.0, 6.0, 6.0, EPSILON)?;
    let island = rect(-2.0, -2.0, 2.0, 2.0, EPSILON)?;
    let region = Region::new([(outer, vec![moat]), (island, vec![])], EPSILON)?;

    assert_abs_diff_eq!(region_area(&region), 400.0 - 144.0 + 16.0, epsilon = 1.0e-9);
    let polygons = region.polygons();
    assert_eq!(polygons.len(), 2);
    assert_eq!(polygons.iter().map(|(_, holes)| holes.len()).sum::<usize>(), 1);
    let converted = region.to_multi_polygon(as_const!(StrictlyPositiveFinite, 1.0e-3))?;
    let areas = converted.0.iter().map(Area::unsigned_area).sorted_by(f64::total_cmp).collect_vec();
    assert_abs_diff_eq!(areas.as_slice(), [16.0, 256.0].as_slice(), epsilon = 1.0e-9);

    assert_eq!(winding_number(&region, Point2::new(8.0, 0.0), EPSILON), Some(1));
    assert_eq!(winding_number(&region, Point2::new(4.0, 0.0), EPSILON), Some(0));
    assert_eq!(winding_number(&region, Point2::new(0.0, 0.0), EPSILON), Some(1));
    assert_eq!(winding_number(&region, Point2::new(15.0, 0.0), EPSILON), Some(0));
    assert_eq!(winding_number(&region, Point2::new(10.0, 0.0), EPSILON), None);
    Ok(())
}

#[rstest]
#[case::nan_x(Point2::new(f64::NAN, 0.0))]
#[case::inf_y(Point2::new(0.0, f64::INFINITY))]
fn winding_number_returns_none_for_non_finite_points(#[case] query: Point2<f64>) -> Result<(), Failure> {
    let region = Region::from(rect(0.0, 0.0, 10.0, 10.0, EPSILON)?);
    let empty = Region::new(core::iter::empty::<(Polyline<{ Closure::Closed }>, Vec<Polyline<{ Closure::Closed }>>)>(), EPSILON)?;
    assert_eq!(winding_number(&region, query, EPSILON), None);
    assert_eq!(winding_number(&empty, query, EPSILON), None);
    Ok(())
}

#[test]
fn owners_preserves_hole_tangent_to_exterior_at_segment_zero() -> Result<(), Failure> {
    let outer = rect(0.0, 0.0, 10.0, 10.0, EPSILON)?;
    let tangent_hole_cw = Polyline::<{ Closure::Closed }>::new([(Point2::new(2.0, 10.0), 0.0), (Point2::new(6.0, 10.0), 0.0), (Point2::new(6.0, 6.0), 0.0), (Point2::new(2.0, 6.0), 0.0)], EPSILON)?;
    let region = Region::new([(outer, vec![tangent_hole_cw])], EPSILON)?;
    let polygons = region.polygons();
    assert_eq!(polygons.len(), 1);
    assert_eq!(polygons[0].1.len(), 1, "tangent CW hole touching exterior on segment 0 must not be dropped");
    assert_abs_diff_eq!(region.to_multi_polygon(EPSILON)?.unsigned_area(), 84.0, epsilon = 1.0e-8);

    let box_outer = rect(-5.0, -5.0, 5.0, 5.0, EPSILON)?;
    let inscribed_circle = circle(Point2::origin(), 5.0, EPSILON)?;
    let inscribed = Region::new([(box_outer, vec![inscribed_circle])], EPSILON)?;
    let inscribed_polys = inscribed.polygons();
    assert_eq!(inscribed_polys.len(), 1);
    assert_eq!(inscribed_polys[0].1.len(), 1, "inscribed 2-vertex circular hole must retain owner");
    assert_abs_diff_eq!(inscribed.to_multi_polygon(as_const!(StrictlyPositiveFinite, 1.0e-4))?.unsigned_area(), PI.mul_add(-25.0, 100.0), epsilon = 0.005);
    Ok(())
}

#[test]
fn region_refuses_unenclosed_holes_and_overlapping_exteriors() -> Result<(), Failure> {
    let outer = rect(0.0, 0.0, 4.0, 4.0, EPSILON)?;
    let outside_hole = rect(6.0, 0.0, 8.0, 2.0, EPSILON)?;
    let unenclosed = Region::new([(outer.clone(), vec![outside_hole])], EPSILON);
    assert_matches!(&unenclosed, Err(PlanarError::Region { rings }) if rings.iter().any(|(_, defect)| *defect == Defect::Unenclosed));

    let overlapping = Region::new([(outer, vec![]), (rect(2.0, 2.0, 6.0, 6.0, EPSILON)?, vec![])], EPSILON);
    assert_matches!(&overlapping, Err(PlanarError::Region { rings }) if rings.iter().any(|(_, defect)| *defect == Defect::Overlapping));
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(48))]
fn boolean_inclusion_exclusion_and_region_transform_area_law(#[strategy = 0.2_f64..3.5] shift_x: f64, #[strategy = 0.2_f64..3.5] shift_y: f64, #[strategy = 0.4_f64..3.0] scale: f64) {
    let first = rect(0.0, 0.0, 4.0, 4.0, EPSILON)?;
    let second = rect(shift_x, shift_y, shift_x + 4.0, shift_y + 4.0, EPSILON)?;

    let union = boolean(&first, &second, BooleanOp::Or, EPSILON)?;
    let area_or = region_area(&union);
    let area_and = region_area(&boolean(&first, &second, BooleanOp::And, EPSILON)?);
    let intersection_area = (4.0 - shift_x) * (4.0 - shift_y);
    let union_area = 32.0 - intersection_area;
    prop_assert!((area_and - intersection_area).abs() < 1.0e-6, "intersection at ({shift_x}, {shift_y}): {area_and} vs {intersection_area}");
    prop_assert!((area_or - union_area).abs() < 1.0e-6, "union at ({shift_x}, {shift_y}): {area_or} vs {union_area}");

    let similarity = Similarity2::new(Vector2::new(-1.0, 2.0), FRAC_PI_3, scale);
    let mirror = Reflection2::new(Unit::new_normalize(Vector2::new(0.0, 1.0)), 0.0);
    let moved = union.transformed(&similarity, Some(&mirror), EPSILON)?;
    let expected_moved = union_area * scale * scale;
    prop_assert!((region_area(&moved) - expected_moved).abs() < 1.0e-5, "transformed area scales by s^2");
}
