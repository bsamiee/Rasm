use core::f64::consts::FRAC_PI_2;

use approx::assert_abs_diff_eq;
use kurbo::Shape as _;
use linesweeper::BinaryOp;
use nalgebra::{Isometry3, Orthographic3, Perspective3, Point3, Vector3};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{Deflection, Region, regions};
use rasm_drawing_views::{Body, Projection, View, faces, window};
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, box_solid};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tol(value: f64) -> Result<StrictlyPositiveFinite, Failure> { Ok(StrictlyPositiveFinite::new(value)?) }

fn crease() -> Result<Deflection, Failure> { Ok(Deflection::try_new(0.35)?) }

#[rstest]
#[case::front_ortho(Point3::new(0.5, 0.5, 5.0), Vector3::y(), 1, 1.0)]
#[case::isometric_ortho(Point3::new(5.0, 5.0, 5.0), Vector3::z(), 3, 3.0_f64.sqrt())]
fn unit_cube_visible_faces_match_analytical_areas(#[case] eye_pos: Point3<f64>, #[case] up: Vector3<f64>, #[case] want_count: usize, #[case] want_area: f64) -> Result<(), Failure> {
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&eye_pos, &Point3::new(0.5, 0.5, 0.5), &up);
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(cube)], crease()?, tol(1e-3)?, None)?;
    let visible = faces(&view)?;
    assert_eq!(visible.len(), want_count);
    let area: f64 = visible.iter().map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(area, want_area, epsilon = 2e-2);
    Ok(())
}

#[test]
fn perspective_front_face_area_matches_inverse_square_depth_law() -> Result<(), Failure> {
    let cube = box_solid([-0.5, -0.5, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 3.0), &Point3::origin(), &Vector3::y());
    let proj = Projection::Perspective { volume: Perspective3::new(1.0, FRAC_PI_2, 1.0, 20.0), shift: None };
    let view = View::new(eye, proj, vec![Body::Solid(cube)], crease()?, tol(1e-3)?, None)?;
    let visible = faces(&view)?;
    assert_eq!(visible.len(), 1);
    assert_abs_diff_eq!(visible[0].region.area().abs(), 0.25, epsilon = 1e-2);
    Ok(())
}

fn check_faces_partition_of_unity(az: f64, el: f64) -> Result<(), Failure> {
    let tolerance = StrictlyPositiveFinite::new(1e-3)?;
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let radius = 6.0;
    let eye_pos = Point3::new(0.5 + radius * el.cos() * az.cos(), 0.5 + radius * el.cos() * az.sin(), 0.5 + radius * el.sin());
    let eye = Isometry3::look_at_rh(&eye_pos, &Point3::new(0.5, 0.5, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(cube)], Deflection::try_new(0.35)?, tolerance, None)?;
    let visible = faces(&view)?;
    let frame = window(&view);
    let mut sum_area = 0.0;
    for (idx, face) in visible.iter().enumerate() {
        let bbox = face.region.bounding_box();
        assert!(bbox.x0 >= frame.x0 - 1e-2 && bbox.x1 <= frame.x1 + 1e-2 && bbox.y0 >= frame.y0 - 1e-2 && bbox.y1 <= frame.y1 + 1e-2);
        sum_area += face.region.area().abs();
        for other in visible.iter().skip(idx + 1) {
            let overlap = regions::boolean(&face.region, [&other.region], BinaryOp::Intersection, tolerance)?;
            assert_abs_diff_eq!(overlap.area().abs(), 0.0, epsilon = 1e-2);
        }
    }
    let union = regions::boolean(&Region::default(), visible.iter().map(|face| &face.region), BinaryOp::Union, tolerance)?;
    assert_abs_diff_eq!(sum_area, union.area().abs(), epsilon = 2e-2);
    Ok(())
}

#[property_test(config = ProptestConfig { cases: 20, ..ProptestConfig::default() })]
fn visible_faces_form_disjoint_partition_of_unity_within_window(#[strategy = 0.1_f64..1.4] az: f64, #[strategy = 0.2_f64..1.3] el: f64) {
    if let Err(err) = check_faces_partition_of_unity(az, el) {
        prop_assert!(false, "{err}");
    }
}
