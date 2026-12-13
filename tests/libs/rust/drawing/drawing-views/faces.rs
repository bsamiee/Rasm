use core::f64::consts::FRAC_PI_2;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use kurbo::Shape as _;
use linesweeper::BinaryOp;
use nalgebra::{Isometry3, Orthographic3, Perspective3, Point3, Vector3};
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{Deflection, regions};
use rasm_drawing_views::{Body, Projection, View, faces, window};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;
use uom::si::f64::Angle;

use crate::{Failure, TOLERANCE, box_solid};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::front_ortho(Point3::new(0.5, 0.5, 5.0), Vector3::y(), 1, 1.0)]
#[case::isometric_ortho(Point3::new(5.0, 5.0, 5.0), Vector3::z(), 3, 3.0_f64.sqrt())]
fn unit_cube_visible_area_depends_on_view_direction(#[case] eye_pos: Point3<f64>, #[case] up: Vector3<f64>, #[case] want_count: usize, #[case] want_area: f64) -> Result<(), Failure> {
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&eye_pos, &Point3::new(0.5, 0.5, 0.5), &up);
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(cube)], Deflection::try_new(Angle::new::<radian>(0.35))?, TOLERANCE, None)?;
    let visible = faces(&view)?;
    assert_eq!(visible.len(), want_count);
    let area: f64 = visible.iter().map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(area, want_area, epsilon = 2.0e-2);
    Ok(())
}

#[test]
fn perspective_front_face_area_matches_inverse_square_depth_law() -> Result<(), Failure> {
    let cube = box_solid([-0.5, -0.5, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 3.0), &Point3::origin(), &Vector3::y());
    let proj = Projection::Perspective { volume: Perspective3::new(1.0, FRAC_PI_2, 1.0, 20.0), shift: None };
    let view = View::new(eye, proj, vec![Body::Solid(cube)], Deflection::try_new(Angle::new::<radian>(0.35))?, TOLERANCE, None)?;
    let visible = faces(&view)?;
    assert_eq!(visible.len(), 1);
    assert_abs_diff_eq!(visible[0].region.area().abs(), 0.25, epsilon = 1.0e-2);
    Ok(())
}

#[property_test(config = ProptestConfig { cases: 20, ..ProptestConfig::default() })]
fn visible_faces_form_disjoint_partition_of_unity_within_window(#[strategy = 0.1_f64..1.4] az: f64, #[strategy = 0.2_f64..1.3] el: f64) -> Result<(), TestCaseError> {
    let tolerance = TOLERANCE;
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let radius = 6.0;
    let eye_pos = Point3::new((radius * el.cos()).mul_add(az.cos(), 0.5), (radius * el.cos()).mul_add(az.sin(), 0.5), radius.mul_add(el.sin(), 0.5));
    let eye = Isometry3::look_at_rh(&eye_pos, &Point3::new(0.5, 0.5, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(cube)], Deflection::try_new(Angle::new::<radian>(0.35))?, tolerance, None).map_err(Failure::from)?;
    let visible = faces(&view).map_err(Failure::from)?;
    let frame = window(&view);
    let sum_area: f64 = visible.iter().map(|face| face.region.area().abs()).sum();
    let expected = el.cos().mul_add(az.cos() + az.sin(), el.sin());
    prop_assert_eq!(visible.len(), 3, "visible facets at azimuth {}, elevation {}", az, el);
    prop_assert!((sum_area - expected).abs() <= 1.0e-2, "projected cube area {} != {} at ({}, {})", sum_area, expected, az, el);
    visible.iter().map(|face| face.region.bounding_box()).try_for_each(|bbox| {
        prop_assert!(bbox.x0 >= frame.x0 - 1.0e-3 && bbox.x1 <= frame.x1 + 1.0e-3 && bbox.y0 >= frame.y0 - 1.0e-3 && bbox.y1 <= frame.y1 + 1.0e-3, "face bounds {:?} outside {:?}", bbox, frame);
        Ok(())
    })?;
    visible.iter().tuple_combinations().try_for_each(|(face, other)| {
        let overlap = regions::boolean(&face.region, [&other.region], BinaryOp::Intersection, tolerance)?;
        prop_assert!(overlap.area().abs() <= 1.0e-3, "overlap area {} for sources {:?} and {:?}", overlap.area(), face.source, other.source);
        Ok(())
    })
}

#[test]
fn surface_with_near_plane_excluded_triangle_keeps_its_interior_layer() -> Result<(), Failure> {
    let vertices =
        [[-3.0, -3.0, 3.025], [3.0, -3.0, 3.025], [3.0, 3.0, 3.025], [-3.0, 3.0, 3.025], [-1.0, -1.0, 2.0], [1.0, -1.0, 2.0], [1.0, 1.0, 2.0], [-1.0, 1.0, 2.0]].map(|[x, y, z]| Vector::new(x, y, z));
    let sheet = TriMesh::new(vertices.to_vec(), vec![[0, 1, 2], [0, 2, 3], [4, 5, 6], [4, 6, 7]])?;
    let cube = box_solid([-0.5, -0.5, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 5.0), &Point3::origin(), &Vector3::y());
    let projection = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 2.0, 10.0), .. };
    let view = View::new(eye, projection, vec![Body::Surface(sheet), Body::Solid(cube)], Deflection::try_new(Angle::new::<radian>(0.35))?, as_const!(StrictlyPositiveFinite, 0.05), None)?;
    let got = faces(&view)?;
    let area = |body| got.iter().filter(|face| face.body == body).map(|face| face.region.area().abs()).sum::<f64>();
    assert_abs_diff_eq!(area(0), 4.0, epsilon = 0.1);
    assert_abs_diff_eq!(area(1), 0.0, epsilon = 1.0e-3);
    Ok(())
}
