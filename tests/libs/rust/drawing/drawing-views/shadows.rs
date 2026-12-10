use approx::assert_abs_diff_eq;
use kurbo::Shape as _;
use linesweeper::BinaryOp;
use nalgebra::{Isometry3, Orthographic3, Perspective3, Point3, Unit, Vector3};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{Deflection, Region, regions};
use rasm_drawing_views::{Body, Projection, View, faces, shadows, window};
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, box_solid, cylinder_solid};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tol(value: f64) -> Result<StrictlyPositiveFinite, Failure> { Ok(StrictlyPositiveFinite::new(value)?) }

fn crease() -> Result<Deflection, Failure> { Ok(Deflection::try_new(0.35)?) }

#[test]
fn vertical_plate_shadow_on_ground_matches_analytical_cotangent_area() -> Result<(), Failure> {
    let ground = box_solid([-4.0, -4.0, -0.5], [8.0, 8.0, 0.5])?;
    let plate = box_solid([0.0, 0.0, 0.0], [0.1, 1.0, 2.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 10.0), &Point3::origin(), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-4.0, 4.0, -4.0, 4.0, 1.0, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(ground), Body::Solid(plate)], crease()?, tol(1e-3)?, None)?;
    let sun = Unit::new_normalize(Vector3::new(1.0, 0.0, 1.0));
    let shaded = shadows(&view, sun, None)?;
    let ground_shadow: f64 = shaded.iter().filter(|face| face.body == 0).map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(ground_shadow, 2.0, epsilon = 5e-2);
    Ok(())
}

#[test]
fn curved_cylinder_shadows_stay_subset_of_visible_faces() -> Result<(), Failure> {
    let tolerance = tol(1e-3)?;
    let ground = box_solid([-3.0, -3.0, -0.5], [6.0, 6.0, 0.5])?;
    let cyl = cylinder_solid(0.6, 1.5, 24)?;
    let eye = Isometry3::look_at_rh(&Point3::new(4.0, 4.0, 5.0), &Point3::new(0.0, 0.0, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(ground), Body::Solid(cyl)], crease()?, tolerance, None)?;
    let sun = Unit::new_normalize(Vector3::new(1.0, 0.3, 1.0));
    let shaded = shadows(&view, sun, None)?;
    let visible = faces(&view)?;
    assert!(!shaded.is_empty());
    let vis_union = regions::boolean(&Region::default(), visible.iter().map(|face| &face.region), BinaryOp::Union, tolerance)?;
    let sh_union = regions::boolean(&Region::default(), shaded.iter().map(|face| &face.region), BinaryOp::Union, tolerance)?;
    let outside = regions::boolean(&sh_union, [&vis_union], BinaryOp::Difference, tolerance)?;
    assert_abs_diff_eq!(outside.area().abs(), 0.0, epsilon = 2e-2);
    Ok(())
}

#[test]
fn grazing_sun_angle_self_shadows_without_sweep_infinity_failure() -> Result<(), Failure> {
    let tolerance = tol(1e-2)?;
    let ground = box_solid([-20.0, -20.0, -0.5], [40.0, 40.0, 0.5])?;
    let tower = box_solid([-1.0, 2.0, 0.0], [2.0, 2.0, 3.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, -1.5, 1.0), &Point3::new(0.0, 5.0, 1.0), &Vector3::z());
    let proj = Projection::Perspective { volume: Perspective3::new(1.0, core::f64::consts::FRAC_PI_2, 0.5, 40.0), shift: None };
    let view = View::new(eye, proj, vec![Body::Solid(ground), Body::Solid(tower)], crease()?, tolerance, None)?;
    for elevation in [1e-16_f64, 1e-6, 1e-3, 1e-2] {
        let grazing_sun = Unit::new_normalize(Vector3::new(0.2, 1.0, elevation));
        let shaded = shadows(&view, grazing_sun, None)?;
        let visible = faces(&view)?;
        assert!(!shaded.is_empty(), "grazing elevation {elevation} must produce valid shadows");
        let vis_area: f64 = visible.iter().map(|face| face.region.area().abs()).sum();
        let sh_area: f64 = shaded.iter().map(|face| face.region.area().abs()).sum();
        assert!(sh_area <= vis_area + 0.1, "shadow area {sh_area} exceeded visible area {vis_area} at elevation {elevation}");
    }
    Ok(())
}

fn check_shadow_subset(sun_az: f64, sun_el: f64) -> Result<(), Failure> {
    let tolerance = StrictlyPositiveFinite::new(1e-3)?;
    let ground = box_solid([-3.0, -3.0, -0.5], [6.0, 6.0, 0.5])?;
    let tower = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.5])?;
    let eye = Isometry3::look_at_rh(&Point3::new(5.0, 5.0, 6.0), &Point3::new(0.5, 0.5, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(ground), Body::Solid(tower)], Deflection::try_new(0.35)?, tolerance, None)?;
    let sun = Unit::new_normalize(Vector3::new(sun_el.cos() * sun_az.cos(), sun_el.cos() * sun_az.sin(), sun_el.sin()));
    let shaded = shadows(&view, sun, None)?;
    let visible = faces(&view)?;
    let vis_union = regions::boolean(&Region::default(), visible.iter().map(|face| &face.region), BinaryOp::Union, tolerance)?;
    let sh_union = regions::boolean(&Region::default(), shaded.iter().map(|face| &face.region), BinaryOp::Union, tolerance)?;
    let outside = regions::boolean(&sh_union, [&vis_union], BinaryOp::Difference, tolerance)?;
    assert_abs_diff_eq!(outside.area().abs(), 0.0, epsilon = 2e-2);
    Ok(())
}

#[property_test(config = ProptestConfig { cases: 16, ..ProptestConfig::default() })]
fn cast_shadows_are_always_geometric_subset_of_visible_faces(#[strategy = 0.1_f64..3.0] sun_az: f64, #[strategy = 0.3_f64..1.3] sun_el: f64) {
    if let Err(err) = check_shadow_subset(sun_az, sun_el) {
        prop_assert!(false, "{err}");
    }
}
