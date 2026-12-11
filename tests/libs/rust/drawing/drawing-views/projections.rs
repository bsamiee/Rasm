use core::assert_matches;
use core::f64::consts::FRAC_PI_2;

use approx::assert_abs_diff_eq;
use kurbo::Point;
use manifold_rust::cancel::CancelToken;
use nalgebra::{Isometry3, Orthographic3, Perspective3, Point3, Vector2, Vector3};
use rasm_drawing::Deflection;
use rasm_drawing_views::{Body, Projection, View, ViewsError, project, window};
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, Missing, box_solid};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn orthographic_projection_preserves_view_plane_coordinates_and_bounds() -> Result<(), Failure> {
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 5.0), &Point3::origin(), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 4.0, -2.0, 5.0, 1.0, 10.0), receding: None };
    let view = View::new(eye, proj, Vec::<Body>::new(), Deflection::try_new(0.5)?, StrictlyPositiveFinite::new(1.0e-3)?, None)?;
    let frame_window = window(&view);
    assert_abs_diff_eq!(frame_window.x0, -3.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(frame_window.y0, -2.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(frame_window.x1, 4.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(frame_window.y1, 5.0, epsilon = 1.0e-12);
    let projected = project(&view, &Point3::new(1.5, -0.75, 2.0)).ok_or(Failure::Missing(Missing::ProjectedPoint))?;
    assert_abs_diff_eq!(projected.x, 1.5, epsilon = 1.0e-12);
    assert_abs_diff_eq!(projected.y, -0.75, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn oblique_parallel_projection_shears_by_receding_vector_times_depth() -> Result<(), Failure> {
    let eye = Isometry3::identity();
    let proj = Projection::Parallel { volume: Orthographic3::new(-5.0, 5.0, -5.0, 5.0, 0.0, 10.0), receding: Some(Vector2::new(0.5, 0.25)) };
    let view = View::new(eye, proj, Vec::<Body>::new(), Deflection::try_new(0.5)?, StrictlyPositiveFinite::new(1.0e-3)?, None)?;
    let near_pt = project(&view, &Point3::new(1.0, 2.0, 0.0)).ok_or(Failure::Missing(Missing::ProjectedPoint))?;
    let deep_pt = project(&view, &Point3::new(1.0, 2.0, -4.0)).ok_or(Failure::Missing(Missing::ProjectedPoint))?;
    assert_abs_diff_eq!(near_pt.x, 1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(near_pt.y, 2.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(deep_pt.x - near_pt.x, 2.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(deep_pt.y - near_pt.y, 1.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn perspective_projection_scales_inversely_with_depth_and_rejects_behind_eye() -> Result<(), Failure> {
    let eye = Isometry3::identity();
    let proj = Projection::Perspective { volume: Perspective3::new(1.0, FRAC_PI_2, 1.0, 20.0), shift: None };
    let view = View::new(eye, proj, Vec::<Body>::new(), Deflection::try_new(0.5)?, StrictlyPositiveFinite::new(1.0e-3)?, None)?;
    let frame_window = window(&view);
    assert_abs_diff_eq!(frame_window.x0, -1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(frame_window.y0, -1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(frame_window.x1, 1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(frame_window.y1, 1.0, epsilon = 1.0e-12);
    let front = project(&view, &Point3::new(2.0, -4.0, -4.0)).ok_or(Failure::Missing(Missing::ProjectedPoint))?;
    assert_abs_diff_eq!(front.x, 0.5, epsilon = 1.0e-12);
    assert_abs_diff_eq!(front.y, -1.0, epsilon = 1.0e-12);
    assert_eq!(project(&view, &Point3::new(1.0, 1.0, 2.0)), None, "point behind eye must project to None");
    assert_eq!(project(&view, &Point3::new(0.0, 0.0, 0.0)), None, "point at eye w=0 must project to None");

    let shifted_proj = Projection::Perspective { volume: Perspective3::new(1.0, FRAC_PI_2, 1.0, 20.0), shift: Some(Vector2::new(0.25, -0.5)) };
    let shifted = View::new(eye, shifted_proj, Vec::<Body>::new(), Deflection::try_new(0.5)?, StrictlyPositiveFinite::new(1.0e-3)?, None)?;
    let shifted_window = window(&shifted);
    assert_abs_diff_eq!(shifted_window.x0, -0.75, epsilon = 1.0e-12);
    assert_abs_diff_eq!(shifted_window.x1, 1.25, epsilon = 1.0e-12);
    assert_abs_diff_eq!(shifted_window.y0, -1.5, epsilon = 1.0e-12);
    assert_abs_diff_eq!(shifted_window.y1, 0.5, epsilon = 1.0e-12);
    let shifted_pt = project(&shifted, &Point3::new(0.0, 0.0, -2.0)).ok_or(Failure::Missing(Missing::ProjectedPoint))?;
    assert_abs_diff_eq!(shifted_pt.distance(Point::new(0.0, 0.0)), 0.0, epsilon = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::inverted_ortho(Projection::Parallel { volume: Orthographic3::new(-1.0, 1.0, -1.0, 1.0, 5.0, 1.0), receding: None }, 5.0, 1.0)]
#[case::infinite_shift(Projection::Perspective { volume: Perspective3::new(1.0, FRAC_PI_2, 1.0, 10.0), shift: Some(Vector2::new(f64::INFINITY, 0.0)) }, 1.0, 10.0)]
#[case::non_positive_perspective_near(Projection::Perspective { volume: Perspective3::new(1.0, FRAC_PI_2, -1.0, 10.0), shift: None }, -1.0, 10.0)]
#[case::non_finite_receding(Projection::Parallel { volume: Orthographic3::new(-1.0, 1.0, -1.0, 1.0, 1.0, 5.0), receding: Some(Vector2::new(f64::NAN, 0.0)) }, 1.0, 5.0)]
fn invalid_projection_volumes_report_the_refused_depths(#[case] projection: Projection, #[case] expected_near: f64, #[case] expected_far: f64) -> Result<(), Failure> {
    let Err(errors) = View::new(Isometry3::identity(), projection, Vec::<Body>::new(), Deflection::try_new(0.5)?, StrictlyPositiveFinite::new(1.0e-3)?, None) else {
        return Err(Failure::Missing(Missing::VolumeError));
    };
    assert_matches!(errors.first(), ViewsError::Volume { near, far } if (*near - expected_near).abs() < 1.0e-12 && (*far - expected_far).abs() < 1.0e-12);
    Ok(())
}

#[test]
fn cancelled_token_stops_view_construction() -> Result<(), Failure> {
    let token = CancelToken::new();
    token.cancel();
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(3.0, 3.0, 3.0), &Point3::new(0.5, 0.5, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 0.1, 20.0), receding: None };
    let Err(errors) = View::new(eye, proj, vec![Body::Solid(cube)], Deflection::try_new(0.5)?, StrictlyPositiveFinite::new(1.0e-3)?, Some(&token)) else {
        return Err(Failure::Missing(Missing::CancelledError));
    };
    assert_matches!(errors.first(), ViewsError::Cancelled);
    Ok(())
}
