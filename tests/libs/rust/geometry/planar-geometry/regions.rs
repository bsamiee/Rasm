use core::assert_matches;
use core::f64::consts::{FRAC_PI_3, PI};

use approx::assert_abs_diff_eq;
use cavalier_contours::polyline::BooleanOp;
use geo::Area;
use itertools::Itertools as _;
use nalgebra::{Point2, Reflection2, Similarity2, Unit, Vector2};
use proptest::{prop_assert, property_test};
use rasm_planar_geometry::paths::{Closure, Polyline};
use rasm_planar_geometry::{Defect, PlanarError, Region};
use rstest::rstest;
use typed_floats::as_const;

use crate::fixtures::{EPSILON, circle, island_in_moat, linear, rect};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn vesica_piscis_arc_booleans_match_closed_form_areas() -> Result<(), PlanarError> {
    let left = circle(Point2::origin(), 1.0)?;
    let right = circle(Point2::new(1.0, 0.0), 1.0)?;
    let lens = 2.0 * PI / 3.0 - 3.0_f64.sqrt() / 2.0;
    let areas = [BooleanOp::And, BooleanOp::Or, BooleanOp::Not, BooleanOp::Xor].try_map(|operation| Region::boolean(&left, &right, operation, EPSILON).map(|region| region.area()))?;
    assert_abs_diff_eq!(areas, [lens, 2.0_f64.mul_add(PI, -lens), PI - lens, 2.0 * (PI - lens)], epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn three_level_island_in_hole_region_preserves_nesting_and_winding_numbers() -> Result<(), PlanarError> {
    let region = island_in_moat()?;

    assert_abs_diff_eq!(region.area(), 400.0 - 144.0 + 16.0, epsilon = 1.0e-9);
    let polygons = region.polygons();
    assert_eq!(polygons.len(), 2);
    assert_eq!(polygons.iter().map(|(_, holes)| holes.len()).sum::<usize>(), 1);
    let converted = region.to_multi_polygon(as_const!(StrictlyPositiveFinite, 1.0e-3))?;
    let areas = converted.0.iter().map(Area::unsigned_area).sorted_by(f64::total_cmp).collect_vec();
    assert_abs_diff_eq!(areas.as_slice(), [16.0, 256.0].as_slice(), epsilon = 1.0e-9);

    let winding = [8.0, 4.0, 0.0, 15.0, 10.0].map(|x| region.winding_number(Point2::new(x, 0.0), EPSILON));
    assert_eq!(winding, [Some(1), Some(0), Some(1), Some(0), None]);
    Ok(())
}

#[rstest]
#[case::nan_x(Point2::new(f64::NAN, 0.0))]
#[case::inf_y(Point2::new(0.0, f64::INFINITY))]
fn winding_number_returns_none_for_non_finite_points(#[case] query: Point2<f64>) -> Result<(), PlanarError> {
    let region = Region::from(rect(0.0, 0.0, 10.0, 10.0)?);
    let empty = Region::new::<_, [Polyline<{ Closure::Closed }>; 0]>([], EPSILON)?;
    assert_eq!(region.winding_number(query, EPSILON), None);
    assert_eq!(empty.winding_number(query, EPSILON), None);
    Ok(())
}

#[test]
fn owners_preserves_hole_tangent_to_exterior_at_segment_zero() -> Result<(), PlanarError> {
    let tangent_hole_cw = linear([(2.0, 10.0), (6.0, 10.0), (6.0, 6.0), (2.0, 6.0)], EPSILON)?;
    let region = Region::new([(rect(0.0, 0.0, 10.0, 10.0)?, [tangent_hole_cw])], EPSILON)?;
    let polygons = region.polygons();
    assert_eq!(polygons.len(), 1);
    assert_eq!(polygons[0].1.len(), 1, "tangent CW hole touching exterior on segment 0 must not be dropped");
    assert_abs_diff_eq!(region.to_multi_polygon(EPSILON)?.unsigned_area(), 84.0, epsilon = 1.0e-8);

    let inscribed = Region::new([(rect(-5.0, -5.0, 5.0, 5.0)?, [circle(Point2::origin(), 5.0)?])], EPSILON)?;
    let inscribed_polys = inscribed.polygons();
    assert_eq!(inscribed_polys.len(), 1);
    assert_eq!(inscribed_polys[0].1.len(), 1, "inscribed 2-vertex circular hole must retain owner");
    assert_abs_diff_eq!(inscribed.to_multi_polygon(as_const!(StrictlyPositiveFinite, 1.0e-4))?.unsigned_area(), PI.mul_add(-25.0, 100.0), epsilon = 0.005);
    Ok(())
}

#[test]
fn region_refuses_unenclosed_holes_and_overlapping_exteriors() -> Result<(), PlanarError> {
    let outer = rect(0.0, 0.0, 4.0, 4.0)?;
    let unenclosed = Region::new([(outer.clone(), [rect(6.0, 0.0, 8.0, 2.0)?])], EPSILON);
    assert_matches!(&unenclosed, Err(PlanarError::Region { rings }) if rings.iter().any(|(_, defect)| *defect == Defect::Unenclosed));

    let overlapping = Region::new([(outer, []), (rect(2.0, 2.0, 6.0, 6.0)?, [])], EPSILON);
    assert_matches!(&overlapping, Err(PlanarError::Region { rings }) if rings.iter().any(|(_, defect)| *defect == Defect::Overlapping));
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(48))]
fn boolean_inclusion_exclusion_and_region_transform_area_law(#[strategy = 0.2_f64..3.5] shift_x: f64, #[strategy = 0.2_f64..3.5] shift_y: f64, #[strategy = 0.4_f64..3.0] scale: f64) {
    let first = rect(0.0, 0.0, 4.0, 4.0)?;
    let second = rect(shift_x, shift_y, shift_x + 4.0, shift_y + 4.0)?;

    let union = Region::boolean(&first, &second, BooleanOp::Or, EPSILON)?;
    let area_or = union.area();
    let area_and = Region::boolean(&first, &second, BooleanOp::And, EPSILON)?.area();
    let intersection_area = (4.0 - shift_x) * (4.0 - shift_y);
    let union_area = 32.0 - intersection_area;
    prop_assert!((area_and - intersection_area).abs() < 1.0e-6, "intersection at ({shift_x}, {shift_y}): {area_and} vs {intersection_area}");
    prop_assert!((area_or - union_area).abs() < 1.0e-6, "union at ({shift_x}, {shift_y}): {area_or} vs {union_area}");

    let similarity = Similarity2::new(Vector2::new(-1.0, 2.0), FRAC_PI_3, scale);
    let mirror = Reflection2::new(Unit::new_normalize(Vector2::new(0.0, 1.0)), 0.0);
    let moved = union.transformed(&similarity, Some(&mirror), EPSILON)?;
    let expected_moved = union_area * scale * scale;
    prop_assert!((moved.area() - expected_moved).abs() < 1.0e-5, "transformed area scales by s^2");
}
