use core::assert_matches;
use core::f64::consts::FRAC_PI_2;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use kurbo::Point;
use manifold_rust::cancel::CancelToken;
use nalgebra::{Isometry3, Orthographic3, Perspective3, Point3, Vector2, Vector3};
use rasm_drawing::Deflection;
use rasm_drawing::views::{Body, Projection, View, ViewError};
use rstest::rstest;
use uom::si::angle::radian;
use uom::si::f64::Angle;

use super::{TOLERANCE, box_solid};
use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn projection_view(eye: Isometry3<f64>, projection: Projection) -> Result<View, Failure> {
    View::new(eye, projection, [], Deflection::try_new(Angle::new::<radian>(0.5))?, TOLERANCE, None).map_err(Failure::from)
}

#[test]
fn orthographic_projection_preserves_view_plane_coordinates_and_bounds() -> Result<(), Failure> {
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 5.0), &Point3::origin(), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 4.0, -2.0, 5.0, 1.0, 10.0), receding: None };
    let view = projection_view(eye, proj)?;
    let kurbo::Rect { x0, y0, x1, y1 } = view.window();
    assert_abs_diff_eq!([x0, y0, x1, y1], [-3.0, -2.0, 4.0, 5.0], epsilon = 1.0e-12);
    let projected = view.project(&Point3::new(1.5, -0.75, 2.0)).ok_or(Location::caller())?;
    assert_abs_diff_eq!([projected.x, projected.y], [1.5, -0.75], epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn oblique_parallel_projection_shears_by_receding_vector_times_depth() -> Result<(), Failure> {
    let eye = Isometry3::identity();
    let proj = Projection::Parallel { volume: Orthographic3::new(-5.0, 5.0, -5.0, 5.0, 0.0, 10.0), receding: Some(Vector2::new(0.5, 0.25)) };
    let view = projection_view(eye, proj)?;
    let near_pt = view.project(&Point3::new(1.0, 2.0, 0.0)).ok_or(Location::caller())?;
    let deep_pt = view.project(&Point3::new(1.0, 2.0, -4.0)).ok_or(Location::caller())?;
    let offset = deep_pt - near_pt;
    assert_abs_diff_eq!([near_pt.x, near_pt.y, offset.x, offset.y], [1.0, 2.0, 2.0, 1.0], epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn perspective_projection_scales_inversely_with_depth_and_rejects_behind_eye() -> Result<(), Failure> {
    let eye = Isometry3::identity();
    let proj = Projection::Perspective { volume: Perspective3::new(1.0, FRAC_PI_2, 1.0, 20.0), shift: None };
    let view = projection_view(eye, proj)?;
    let kurbo::Rect { x0, y0, x1, y1 } = view.window();
    assert_abs_diff_eq!([x0, y0, x1, y1], [-1.0, -1.0, 1.0, 1.0], epsilon = 1.0e-12);
    let front = view.project(&Point3::new(2.0, -4.0, -4.0)).ok_or(Location::caller())?;
    assert_abs_diff_eq!([front.x, front.y], [0.5, -1.0], epsilon = 1.0e-12);
    assert_eq!(view.project(&Point3::new(1.0, 1.0, 2.0)), None, "point behind eye must project to None");
    assert_eq!(view.project(&Point3::new(0.0, 0.0, 0.0)), None, "point at eye w=0 must project to None");

    let shifted_proj = Projection::Perspective { volume: Perspective3::new(1.0, FRAC_PI_2, 1.0, 20.0), shift: Some(Vector2::new(0.25, -0.5)) };
    let shifted = projection_view(eye, shifted_proj)?;
    let window = shifted.window();
    assert_abs_diff_eq!([window.x0, window.y0, window.x1, window.y1], [-0.75, -1.5, 1.25, 0.5], epsilon = 1.0e-12);
    let shifted_pt = shifted.project(&Point3::new(0.0, 0.0, -2.0)).ok_or(Location::caller())?;
    assert_abs_diff_eq!(shifted_pt.distance(Point::new(0.0, 0.0)), 0.0, epsilon = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::inverted_ortho(Projection::Parallel { volume: Orthographic3::new(-1.0, 1.0, -1.0, 1.0, 5.0, 1.0), receding: None }, 5.0, 1.0)]
#[case::infinite_shift(Projection::Perspective { volume: Perspective3::new(1.0, FRAC_PI_2, 1.0, 10.0), shift: Some(Vector2::new(f64::INFINITY, 0.0)) }, 1.0, 10.0)]
#[case::non_positive_perspective_near(Projection::Perspective { volume: Perspective3::new(1.0, FRAC_PI_2, -1.0, 10.0), shift: None }, -1.0, 10.0)]
#[case::non_finite_receding(Projection::Parallel { volume: Orthographic3::new(-1.0, 1.0, -1.0, 1.0, 1.0, 5.0), receding: Some(Vector2::new(f64::NAN, 0.0)) }, 1.0, 5.0)]
fn invalid_projection_volumes_report_the_refused_depths(#[case] projection: Projection, #[case] expected_near: f64, #[case] expected_far: f64) -> Result<(), Failure> {
    let errors = View::new(Isometry3::identity(), projection, [], Deflection::try_new(Angle::new::<radian>(0.5))?, TOLERANCE, None).err().ok_or(Location::caller())?;
    assert_matches!(errors.first(), ViewError::Volume { near, far } if (*near - expected_near).abs() < 1.0e-12 && (*far - expected_far).abs() < 1.0e-12);
    Ok(())
}

#[test]
fn cancelled_token_stops_view_construction() -> Result<(), Failure> {
    let token = CancelToken::new();
    token.cancel();
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(3.0, 3.0, 3.0), &Point3::new(0.5, 0.5, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 0.1, 20.0), receding: None };
    let errors = View::new(eye, proj, [Body::Solid(cube)], Deflection::try_new(Angle::new::<radian>(0.5))?, TOLERANCE, Some(&token)).err().ok_or(Location::caller())?;
    assert_matches!(errors.first(), ViewError::Cancelled);
    Ok(())
}
