use core::f64::consts::PI;

use approx::assert_abs_diff_eq;
use color::{OpaqueColor, Srgb};
use enum_map::EnumMap;
use kurbo::Shape as _;
use nalgebra::{Isometry3, Orthographic3, Point3, Translation3, UnitQuaternion, Vector3};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{Class, Color, Deflection, Edge, EdgeKind, Element, Pen, Visibility, Width};
use rasm_drawing_views::{Body, Projection, View, edges, faces, strokes, window};
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, box_solid, quad_surface};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tol(value: f64) -> Result<StrictlyPositiveFinite, Failure> { Ok(StrictlyPositiveFinite::new(value)?) }

fn crease() -> Result<Deflection, Failure> { Ok(Deflection::try_new(0.35)?) }

fn class_length(items: &[Edge], kind: EdgeKind, visibility: Visibility) -> f64 {
    items.iter().filter(|edge| edge.class == Class { kind, visibility }).map(|edge| edge.path.perimeter(1e-4)).sum()
}

#[test]
fn isometric_unit_cube_matches_exact_analytical_silhouette_crease_and_hidden_perimeters() -> Result<(), Failure> {
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(5.0, 5.0, 5.0), &Point3::new(0.5, 0.5, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(cube)], crease()?, tol(1e-3)?, None)?;
    let got = edges(&view)?;
    let frame = window(&view);
    for edge in &got {
        let bbox = edge.path.bounding_box();
        assert!(bbox.x0 >= frame.x0 - 1e-2 && bbox.x1 <= frame.x1 + 1e-2 && bbox.y0 >= frame.y0 - 1e-2 && bbox.y1 <= frame.y1 + 1e-2, "edge outside window: {bbox:?}");
    }
    let root6 = 6.0_f64.sqrt();
    assert_abs_diff_eq!(class_length(&got, EdgeKind::Silhouette, Visibility::Visible), 2.0 * root6, epsilon = 2e-2);
    assert_abs_diff_eq!(class_length(&got, EdgeKind::Crease, Visibility::Visible), root6, epsilon = 2e-2);
    assert_abs_diff_eq!(class_length(&got, EdgeKind::Crease, Visibility::Hidden), root6, epsilon = 2e-2);
    Ok(())
}

#[test]
fn occluding_front_cube_splits_rear_wall_and_hides_occluded_spans() -> Result<(), Failure> {
    let rear = box_solid([0.0, 0.0, 0.0], [2.0, 2.0, 0.2])?;
    let front = box_solid([0.5, 0.5, 1.0], [1.0, 1.0, 0.5])?;
    let eye = Isometry3::look_at_rh(&Point3::new(1.0, 1.0, 5.0), &Point3::new(1.0, 1.0, 0.0), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 0.5, 10.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(rear), Body::Solid(front)], crease()?, tol(1e-3)?, None)?;
    let visible_faces = faces(&view)?;
    let rear_area: f64 = visible_faces.iter().filter(|face| face.body == 0).map(|face| face.region.area().abs()).sum();
    let front_area: f64 = visible_faces.iter().filter(|face| face.body == 1).map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(front_area, 1.0, epsilon = 2e-2);
    assert_abs_diff_eq!(rear_area, 3.0, epsilon = 2e-2);
    Ok(())
}

#[test]
fn intersecting_boxes_generate_meeting_crease_and_piercing_splits() -> Result<(), Failure> {
    let first = box_solid([0.0, 0.0, 0.0], [2.0, 2.0, 2.0])?;
    let second = box_solid([1.0, 0.5, 0.5], [2.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(4.0, 4.0, 4.0), &Point3::new(1.0, 1.0, 1.0), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-4.0, 4.0, -4.0, 4.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(first), Body::Solid(second)], crease()?, tol(1e-3)?, None)?;
    let got = edges(&view)?;
    assert!(class_length(&got, EdgeKind::Crease, Visibility::Visible) > 2.0, "intersecting boxes must emit visible meeting creases");
    assert!(class_length(&got, EdgeKind::Crease, Visibility::Hidden) > 0.5, "pierced interior segments must be classified hidden");
    Ok(())
}

#[test]
fn strokes_orders_painter_priority_with_visible_cut_on_top() -> Result<(), Failure> {
    let tolerance = tol(1e-3)?;
    let cube = box_solid([0.0, 0.0, 0.0], [2.0, 2.0, 2.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(1.0, 1.0, 3.0), &Point3::new(1.0, 1.0, 0.0), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 2.0, 10.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(cube)], crease()?, tolerance, None)?;
    let got_edges = edges(&view)?;
    let styles = EnumMap::from_fn(|class: Class| {
        let code = match (class.visibility, class.kind) {
            (Visibility::Visible, EdgeKind::Cut) => 1.0_f32,
            (Visibility::Visible, EdgeKind::Silhouette) => 0.8_f32,
            (Visibility::Visible, EdgeKind::Boundary) => 0.6_f32,
            (Visibility::Visible, EdgeKind::Crease) => 0.4_f32,
            (Visibility::Hidden, _) => 0.1_f32,
        };
        (Pen { width: Width::try_new(0.25).unwrap_or_else(|_| unreachable!()), color: Color::Srgb(OpaqueColor::<Srgb>::new([code, 0.0, 0.0])), .. }, None)
    });
    let drawn = strokes(got_edges, &styles, tolerance)?;
    let Some(Element::Stroke { pen: last_pen, .. }) = drawn.last() else {
        return Err(Failure::Missing("topmost stroke"));
    };
    assert_eq!(last_pen.color, Color::Srgb(OpaqueColor::<Srgb>::new([1.0, 0.0, 0.0])), "Visible+Cut must paint last (on top)");
    Ok(())
}

#[test]
fn untrimmed_surface_in_front_of_near_plane_never_occludes_visible_cube() -> Result<(), Failure> {
    let tolerance = tol(0.05)?;
    let out_of_frustum_quad = quad_surface([[-2.0, -2.0, 3.025], [2.0, -2.0, 3.025], [2.0, 2.0, 3.025], [-2.0, 2.0, 3.025]])?;
    let cube = box_solid([-0.5, -0.5, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 5.0), &Point3::origin(), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 2.0, 10.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Surface(out_of_frustum_quad), Body::Solid(cube)], crease()?, tolerance, None)?;

    let got_faces = faces(&view)?;
    let cube_area: f64 = got_faces.iter().filter(|face| face.body == 1).map(|face| face.region.area().abs()).sum();
    let surface_area: f64 = got_faces.iter().filter(|face| face.body == 0).map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(surface_area, 0.0, epsilon = 1e-3);
    assert_abs_diff_eq!(cube_area, 1.0, epsilon = 2e-2);

    let got_edges = edges(&view)?;
    assert_abs_diff_eq!(class_length(&got_edges, EdgeKind::Silhouette, Visibility::Visible), 4.0, epsilon = 5e-2);
    Ok(())
}

fn check_rigid_equivariance(shift: [f64; 3], axis: [f64; 3]) -> Result<(), Failure> {
    let tolerance = StrictlyPositiveFinite::new(1e-3)?;
    let deflection = Deflection::try_new(0.35)?;
    let base_cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let base_eye = Isometry3::look_at_rh(&Point3::new(4.0, 3.0, 5.0), &Point3::new(0.5, 0.5, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 0.5, 20.0), receding: None };

    let rigid = Isometry3::from_parts(Translation3::from(shift), UnitQuaternion::from_scaled_axis(Vector3::from(axis)));
    let moved_cube = rasm_mesh::transform(&base_cube, &nalgebra::Affine3::from_matrix_unchecked(rigid.to_homogeneous()), None)?.ok_or(Failure::Missing("moved cube"))?;
    let moved_eye = base_eye * rigid.inverse();

    let view_a = View::new(base_eye, proj, vec![Body::Solid(base_cube)], deflection, tolerance, None)?;
    let view_b = View::new(moved_eye, proj, vec![Body::Solid(moved_cube)], deflection, tolerance, None)?;

    let area_a: f64 = faces(&view_a)?.iter().map(|face| face.region.area().abs()).sum();
    let area_b: f64 = faces(&view_b)?.iter().map(|face| face.region.area().abs()).sum();
    assert_abs_diff_eq!(area_a, area_b, epsilon = 2e-2);

    let edges_a = edges(&view_a)?;
    let edges_b = edges(&view_b)?;
    assert_abs_diff_eq!(class_length(&edges_a, EdgeKind::Silhouette, Visibility::Visible), class_length(&edges_b, EdgeKind::Silhouette, Visibility::Visible), epsilon = 2e-2);
    assert_abs_diff_eq!(class_length(&edges_a, EdgeKind::Crease, Visibility::Visible), class_length(&edges_b, EdgeKind::Crease, Visibility::Visible), epsilon = 2e-2);
    Ok(())
}

#[property_test(config = ProptestConfig { cases: 24, ..ProptestConfig::default() })]
fn hlr_and_faces_are_equivariant_under_3d_rigid_isometry(
    #[strategy = proptest::array::uniform3(-10.0_f64..10.0)] shift: [f64; 3],
    #[strategy = proptest::array::uniform3(-PI..PI)] axis: [f64; 3],
) {
    if let Err(err) = check_rigid_equivariance(shift, axis) {
        prop_assert!(false, "{err}");
    }
}

#[test]
fn isometric_l_building_wireframe_snapshot() -> Result<(), Failure> {
    let wing_a = box_solid([0.0, 0.0, 0.0], [2.0, 1.0, 1.5])?;
    let wing_b = box_solid([0.0, 1.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(6.0, 6.0, 6.0), &Point3::new(0.75, 0.75, 0.5), &Vector3::z());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 0.5, 20.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(wing_a), Body::Solid(wing_b)], crease()?, tol(1e-3)?, None)?;
    let mut summary = edges(&view)?
        .into_iter()
        .map(|edge| format!("{:?}:{:?}:{:.3}", edge.class.visibility, edge.class.kind, edge.path.perimeter(1e-4)))
        .collect::<Vec<_>>();
    summary.sort();
    insta::with_settings!({ prepend_module_to_snapshot => false }, {
        insta::assert_snapshot!("l-building-isometric-wireframe", summary.join("\n"));
    });
    Ok(())
}
