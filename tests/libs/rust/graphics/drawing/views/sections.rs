use core::panic::Location;

use approx::assert_abs_diff_eq;
use kurbo::Shape as _;
use nalgebra::{Isometry3, Orthographic3, Point3, Vector3};
use rasm_drawing::Visibility;
use rasm_drawing::views::{Body, EdgeKind, Projection};

use super::{TOLERANCE, box_solid, class_length, move_solid, quad_surface, rigid_motion, view};
use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn near_plane_section_of_unit_cube_produces_unit_cap_and_four_units_of_cut_edges() -> Result<(), Failure> {
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.5, 0.5, 2.0), &Point3::new(0.5, 0.5, 0.0), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 1.5, 10.0), receding: None };
    let view = view(eye, proj, [Body::Solid(cube)], TOLERANCE)?;
    let caps = view.sections()?;
    let [(body, cap)] = caps.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(*body, 0);
    assert_abs_diff_eq!(cap.area().abs(), 1.0, epsilon = 1.0e-2);

    let cut_perimeter = class_length(&view.edges()?, EdgeKind::Cut, Visibility::Visible);
    assert_abs_diff_eq!(cut_perimeter, 4.0, epsilon = 2.0e-2);
    Ok(())
}

#[test]
fn near_plane_crossing_surface_emits_cut_edge_and_no_section_cap() -> Result<(), Failure> {
    let sheet = quad_surface([[0.0, 0.0, 0.0], [2.0, 0.0, 0.0], [2.0, 0.0, 2.0], [0.0, 0.0, 2.0]])?;
    let eye = Isometry3::look_at_rh(&Point3::new(1.0, 1.0, 3.0), &Point3::new(1.0, 0.0, 1.0), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 2.0, 10.0), receding: None };
    let view = view(eye, proj, [Body::Surface(sheet)], TOLERANCE)?;
    assert_eq!(view.sections()?.len(), 0);
    let cut_len: f64 = view.edges()?.iter().filter(|edge| edge.class.kind == EdgeKind::Cut).map(|edge| edge.path.perimeter(1.0e-4)).sum();
    assert_abs_diff_eq!(cut_len, 2.0, epsilon = 1.0e-2);
    Ok(())
}

#[test]
fn solid_entirely_beyond_near_plane_yields_no_sections() -> Result<(), Failure> {
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.5, 0.5, 5.0), &Point3::new(0.5, 0.5, 0.5), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 1.0, 10.0), receding: None };
    let view = view(eye, proj, [Body::Solid(cube)], TOLERANCE)?;
    assert_eq!(view.sections()?.len(), 0);
    Ok(())
}

#[test]
fn section_cap_is_intersected_by_the_view_window() -> Result<(), Failure> {
    let cube = box_solid([-1.0, -1.0, 0.0], [2.0, 2.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 2.0), &Point3::origin(), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-0.5, 0.5, -0.25, 0.25, 1.5, 10.0), .. };
    let view = view(eye, proj, [Body::Solid(cube)], TOLERANCE)?;
    let caps = view.sections()?;
    let [(body, cap)] = caps.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(*body, 0);
    assert_abs_diff_eq!(cap.area().abs(), 0.5, epsilon = 1.0e-3);
    assert_eq!(cap.bounding_box(), kurbo::Rect::new(-0.5, -0.25, 0.5, 0.25));
    Ok(())
}

#[proptest::property_test(config = proptest::test_runner::Config::with_cases(12))]
fn section_area_is_invariant_under_joint_rigid_scene_and_camera_motion(
    #[strategy = proptest::array::uniform3(-4.0_f64..4.0)] shift: [f64; 3],
    #[strategy = proptest::array::uniform3(-1.0_f64..1.0)] axis: [f64; 3],
) -> Result<(), proptest::test_runner::TestCaseError> {
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.5, 0.5, 2.0), &Point3::new(0.5, 0.5, 0.0), &Vector3::y());
    let projection = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 1.5, 10.0), .. };
    let movement = rigid_motion(shift, axis);
    let view = view(eye * movement.inverse(), projection, [Body::Solid(move_solid(&cube, movement)?)], TOLERANCE)?;
    let caps = view.sections().map_err(Failure::from)?;
    let area: f64 = caps.iter().map(|(_, cap)| cap.area().abs()).sum();
    proptest::prop_assert!((area - 1.0).abs() <= 1.0e-2, "section area {area} after rotation {axis:?}, translation {shift:?}");
    Ok(())
}
