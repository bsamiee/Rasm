use core::f64::consts::TAU;

use approx::assert_abs_diff_eq;
use kurbo::Shape as _;
use linesweeper::BinaryOp;
use nalgebra::{Isometry3, Orthographic3, Perspective3, Point3, Unit, Vector3};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{Deflection, Region, regions};
use rasm_drawing_views::{Body, Projection, View, faces, shadows};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;
use uom::si::f64::Angle;

use crate::{Failure, Missing, TOLERANCE, box_solid, cylinder_solid};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::east(1.0, 0.0, 1.0)]
#[case::north(0.0, 1.0, 1.0)]
#[case::diagonal(1.0, 1.0, 2.0)]
#[case::west(-1.0, 0.0, 2.0)]
fn vertical_plate_ground_shadow_area_varies_with_sun_direction(#[case] sx: f64, #[case] sy: f64, #[case] sz: f64) -> Result<(), Failure> {
    let ground = box_solid([-4.0, -4.0, -0.5], [8.0, 8.0, 0.5])?;
    let plate = box_solid([0.0, 0.0, 0.0], [0.1, 1.0, 2.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 10.0), &Point3::origin(), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-4.0, 4.0, -4.0, 4.0, 1.0, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(ground), Body::Solid(plate)], Deflection::try_new(Angle::new::<radian>(0.35))?, TOLERANCE, None)?;
    let sun = Unit::new_normalize(Vector3::new(sx, sy, sz));
    let shaded = shadows(&view, sun, None)?;
    let ground_shadow: f64 = shaded.iter().filter(|face| face.body == 0).map(|face| face.region.area().abs()).sum();
    let expected = 2.0 * 0.1_f64.mul_add(sy.abs(), sx.abs()) / sz;
    assert_abs_diff_eq!(ground_shadow, expected, epsilon = 1.0e-2);
    Ok(())
}

#[test]
fn curved_cylinder_self_shadow_follows_the_facet_terminator() -> Result<(), Failure> {
    let tolerance = TOLERANCE;
    let ground = box_solid([-3.0, -3.0, -0.5], [6.0, 6.0, 0.5])?;
    let cyl = cylinder_solid(0.6, 1.5, 24)?;
    let eye = Isometry3::look_at_rh(&Point3::new(4.0, 4.0, 5.0), &Point3::new(0.0, 0.0, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(ground), Body::Solid(cyl)], Deflection::try_new(Angle::new::<radian>(0.35))?, tolerance, None)?;
    let sun = Unit::new_normalize(Vector3::new(1.0, 0.3, 1.0));
    let shaded = shadows(&view, sun, None)?;
    let visible = faces(&view)?;
    let camera = Unit::new_normalize(Vector3::new(4.0, 4.0, 4.5));
    let side_area = 1.5 * 2.0 * 0.6 * (TAU / 48.0).sin();
    let expected: f64 = (0_u32..24)
        .filter_map(|facet| {
            let angle = (f64::from(facet) + 0.5) * TAU / 24.0;
            let normal = Vector3::new(angle.cos(), angle.sin(), 0.0);
            (normal.dot(&sun) <= 0.0).then_some(side_area * normal.dot(&camera).max(0.0))
        })
        .sum();
    let cylinder_shadow: f64 = shaded.iter().filter(|face| face.body == 1).map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(cylinder_shadow, expected, epsilon = 1.0e-2);
    let vis_union = regions::boolean(&Region::default(), visible.iter().map(|face| &face.region), BinaryOp::Union, tolerance)?;
    let sh_union = regions::boolean(&Region::default(), shaded.iter().map(|face| &face.region), BinaryOp::Union, tolerance)?;
    let outside = regions::boolean(&sh_union, [&vis_union], BinaryOp::Difference, tolerance)?;
    assert_abs_diff_eq!(outside.area().abs(), 0.0, epsilon = 2.0e-2);
    Ok(())
}

#[rstest]
#[case::exact_grazing(0.0)]
#[case::machine_grazing(1.0e-16)]
fn grazing_sun_self_shadows_the_visible_tower(#[case] elevation: f64) -> Result<(), Failure> {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-2);
    let ground = box_solid([-20.0, -20.0, -0.5], [40.0, 40.0, 0.5])?;
    let tower = box_solid([-1.0, 2.0, 0.0], [2.0, 2.0, 3.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, -1.5, 1.0), &Point3::new(0.0, 5.0, 1.0), &Vector3::z());
    let proj = Projection::Perspective { volume: Perspective3::new(1.0, core::f64::consts::FRAC_PI_2, 0.5, 40.0), shift: None };
    let view = View::new(eye, proj, vec![Body::Solid(ground), Body::Solid(tower)], Deflection::try_new(Angle::new::<radian>(0.35))?, tolerance, None)?;
    let grazing_sun = Unit::new_normalize(Vector3::new(0.2, 1.0, elevation));
    let shaded = shadows(&view, grazing_sun, None)?;
    let tower_shadow: f64 = shaded.iter().filter(|face| face.body == 1).map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(tower_shadow, 6.0 / 49.0, epsilon = 0.01);
    Ok(())
}

#[property_test(config = ProptestConfig { cases: 24, ..ProptestConfig::default() })]
fn cast_shadows_are_geometric_subset_of_visible_faces(#[strategy = prop_oneof![1.7_f64..3.0, -1.4_f64..-0.2]] azimuth: f64, #[strategy = 0.3_f64..1.3] elevation: f64) -> Result<(), TestCaseError> {
    let tolerance = TOLERANCE;
    let ground = box_solid([-3.0, -3.0, -0.5], [6.0, 6.0, 0.5])?;
    let tower = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.5])?;
    let eye = Isometry3::look_at_rh(&Point3::new(5.0, 5.0, 6.0), &Point3::new(0.5, 0.5, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(ground), Body::Solid(tower)], Deflection::try_new(Angle::new::<radian>(0.35))?, tolerance, None).map_err(Failure::from)?;
    let sun = Unit::new_normalize(Vector3::new(elevation.cos() * azimuth.cos(), elevation.cos() * azimuth.sin(), elevation.sin()));
    let shaded = shadows(&view, sun, None).map_err(Failure::from)?;
    let visible = faces(&view).map_err(Failure::from)?;
    let vis_union = regions::boolean(&Region::default(), visible.iter().map(|face| &face.region), BinaryOp::Union, tolerance)?;
    let sh_union = regions::boolean(&Region::default(), shaded.iter().map(|face| &face.region), BinaryOp::Union, tolerance)?;
    let outside = regions::boolean(&sh_union, [&vis_union], BinaryOp::Difference, tolerance)?;
    prop_assert!(outside.area().abs() <= 1.0e-2, "shadow area {} outside camera-visible faces for ({}, {})", outside.area(), azimuth, elevation);
    prop_assert!(sh_union.area().abs() > 1.0e-2, "tower must cast or receive shadow at ({}, {})", azimuth, elevation);
    Ok(())
}

#[test]
fn almost_tangent_sun_casts_perspective_shadow_to_the_camera_window() -> Result<(), Failure> {
    let ground = box_solid([-20.0, -20.0, -0.5], [40.0, 40.0, 0.5])?;
    let tower = box_solid([-1.0, 2.0, 0.0], [2.0, 2.0, 3.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, -1.5, 1.0), &Point3::new(0.0, 5.0, 1.0), &Vector3::z());
    let proj = Projection::Perspective { volume: Perspective3::new(1.0, core::f64::consts::FRAC_PI_2, 0.5, 40.0), .. };
    let view = View::new(eye, proj, vec![Body::Solid(ground), Body::Solid(tower)], Deflection::try_new(Angle::new::<radian>(0.35))?, as_const!(StrictlyPositiveFinite, 4.0e-6), None)?;
    let sun = Unit::new_normalize(Vector3::new(0.0, 1.0, 1.0e-6));
    let shade = shadows(&view, sun, None)?;
    let ground_area = shade.iter().filter(|face| face.body == 0).map(|face| face.region.area().abs()).sum::<f64>();
    assert_abs_diff_eq!(ground_area, 0.25 - 1.0 / 49.0, epsilon = 0.02);
    Ok(())
}

#[property_test(config = ProptestConfig { cases: 12, ..ProptestConfig::default() })]
fn jointly_rotating_camera_scene_and_sun_preserves_cast_shadow_area(
    #[strategy = proptest::array::uniform3(-4.0_f64..4.0)] shift: [f64; 3],
    #[strategy = proptest::array::uniform3(-1.0_f64..1.0)] axis: [f64; 3],
) -> Result<(), TestCaseError> {
    let ground = box_solid([-4.0, -4.0, -0.5], [8.0, 8.0, 0.5])?;
    let plate = box_solid([0.0, 0.0, 0.0], [0.1, 1.0, 2.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 10.0), &Point3::origin(), &Vector3::y());
    let projection = Projection::Parallel { volume: Orthographic3::new(-4.0, 4.0, -4.0, 4.0, 1.0, 20.0), .. };
    let movement = Isometry3::from_parts(nalgebra::Translation3::from(shift), nalgebra::UnitQuaternion::from_scaled_axis(Vector3::from(axis)));
    let affine = nalgebra::Affine3::from_matrix_unchecked(movement.to_homogeneous());
    let bodies = [ground, plate].iter().map(|solid| rasm_mesh::transform(solid, &affine, None)?.map(Body::Solid).ok_or(Failure::Missing(Missing::TransformedSolid))).try_collect::<Vec<_>>()?;
    let view = View::new(eye * movement.inverse(), projection, bodies, Deflection::try_new(Angle::new::<radian>(0.35))?, TOLERANCE, None).map_err(Failure::from)?;
    let sun = movement.rotation * Unit::new_normalize(Vector3::new(1.0, 0.0, 1.0));
    let cast = shadows(&view, sun, None).map_err(Failure::from)?;
    let area: f64 = cast.iter().filter(|face| face.body == 0).map(|face| face.region.area().abs()).sum();
    prop_assert!((area - 2.0).abs() <= 2.0e-2, "ground shadow {area} after rotation {axis:?}, translation {shift:?}");
    Ok(())
}

#[test]
fn convex_cube_has_no_cast_or_self_shadow_when_sun_is_aligned_with_camera() -> Result<(), Failure> {
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let center = Point3::new(0.5, 0.5, 0.5);
    let position = Point3::new(4.3, 2.9, 5.1);
    let eye = Isometry3::look_at_rh(&position, &center, &Vector3::z());
    let projection = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 0.5, 20.0), .. };
    let view = View::new(eye, projection, vec![Body::Solid(cube)], Deflection::try_new(Angle::new::<radian>(0.35))?, TOLERANCE, None)?;
    let sun = Unit::new_normalize(position - center);
    let cast = shadows(&view, sun, None)?;
    let area: f64 = cast.iter().map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(area, 0.0, epsilon = 5.0e-3);
    Ok(())
}

#[test]
fn cancelled_shadow_request_reports_cancellation_even_after_view_is_built() -> Result<(), Failure> {
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.5, 0.5, 5.0), &Point3::new(0.5, 0.5, 0.0), &Vector3::y());
    let projection = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 0.5, 20.0), .. };
    let view = View::new(eye, projection, vec![Body::Solid(cube)], Deflection::try_new(Angle::new::<radian>(0.35))?, TOLERANCE, None)?;
    let cancellation = manifold_rust::cancel::CancelToken::new();
    cancellation.cancel();
    let errors = shadows(&view, Vector3::z_axis(), Some(&cancellation)).err().ok_or(Failure::Missing(Missing::CancelledError))?;
    errors.iter().for_each(|error| core::assert_matches!(error, rasm_drawing_views::ViewsError::Cancelled));
    Ok(())
}
