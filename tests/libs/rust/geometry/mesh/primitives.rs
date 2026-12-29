use core::f64::consts::{FRAC_PI_2, PI};
use core::panic::Location;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use bounded_integer::{BoundedU16, BoundedU32};
use itertools::Itertools as _;
use manifold_rust::cancel::CancelToken;
use manifold_rust::types::{Error, WindingRule};
use nalgebra::{Point3, Scale2, Scale3};
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::mass_properties::MassProperties;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::{TriMesh, TriMeshBuilderError, Triangle};
use rasm_mesh::measures::measure;
use rasm_mesh::{Defect, Extrusion, Import, MeshError, Operation, Solid, Taper};
use rstest::rstest;
use uom::si::angle::radian;
use uom::si::f64::Angle;

use crate::errors::Failure;
use crate::fixtures::{UNIT_DENSITY, cuboid, rectangle, volume};

// --- [FIXTURES] ------------------------------------------------------------------------

const TETRAHEDRON_VERTICES: [Vector; 4] = [Vector::ZERO, Vector::new(2.0, 0.0, 0.0), Vector::new(0.0, 2.0, 0.0), Vector::new(0.0, 0.0, 2.0)];
const TETRAHEDRON_FACES: [[u32; 3]; 4] = [[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]];

fn tetrahedron() -> Result<TriMesh, TriMeshBuilderError> { TriMesh::new(TETRAHEDRON_VERTICES.into(), TETRAHEDRON_FACES.into()) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SOLID_MODELING]

#[test]
fn extruded_box_matches_analytic_mass_area_com_and_inertia_tensor() -> Result<(), Failure> {
    let bounds = Aabb::new(Vector::ZERO, Vector::new(2.0, 3.0, 4.0));
    let solid = cuboid([0.0; 3], bounds.extents().to_array())?;
    let props = measure(&solid, UNIT_DENSITY);
    let analytic = MassProperties::from_cuboid(UNIT_DENSITY.get(), bounds.half_extents());
    assert_abs_diff_eq!(props.mass_properties.mass(), analytic.mass(), epsilon = 1.0e-10);
    assert_abs_diff_eq!(props.surface_area, 2.0 * bounds.half_area(), epsilon = 1.0e-10);
    assert_eq!(props.genus, 0);
    assert_abs_diff_eq!(props.mass_properties.local_com.to_array(), bounds.center().to_array(), epsilon = 1.0e-10);
    assert_abs_diff_eq!(props.mass_properties.reconstruct_inertia_matrix().to_cols_array(), analytic.reconstruct_inertia_matrix().to_cols_array(), epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn negative_height_extrusion_preserves_volume_and_reflects_centroid() -> Result<(), Failure> {
    let downward = cuboid([0.0; 3], [2.0, 1.0, -3.0])?;
    let props = measure(&downward, UNIT_DENSITY);
    assert_abs_diff_eq!(props.mass_properties.mass(), 6.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(props.mass_properties.local_com.z, -1.5, epsilon = 1.0e-10);
    Ok(())
}

#[rstest]
#[case::pyramid(0.0)]
#[case::frustum(0.5)]
fn tapered_extrusion_matches_frustum_volume_formula(#[case] factor: f64) -> Result<(), Failure> {
    let taper = Taper::try_new(Scale2::new(factor, factor))?;
    let (side, height) = (2.0, 1.0);
    let solid = Solid::extrude([rectangle([0.0; 2], [side; 2])], height, Extrusion { scale_top: Some(taper), .. }, None)?.ok_or(Location::caller())?;
    assert_abs_diff_eq!(volume(&solid), side * side * height * factor.mul_add(factor, 1.0 + factor) / 3.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn twisted_extrusion_converges_to_cavalieri_volume() -> Result<(), Failure> {
    let centered = rectangle([-1.0, -0.5], [2.0, 1.0]);
    let [err_coarse, err_fine] = [24, 96].try_map(|n_divisions| -> Result<_, Failure> {
        let solid = Solid::extrude([centered], 3.0, Extrusion { n_divisions, twist: Angle::new::<radian>(FRAC_PI_2), .. }, None)?.ok_or(Location::caller())?;
        Ok((volume(&solid) - 6.0).abs())
    })?;
    assert!(err_fine < 0.05 && err_fine < err_coarse / 3.0, "twisted prism converges to Cavalieri volume 6.0: coarse_err={err_coarse} fine_err={err_fine}");
    Ok(())
}

#[test]
fn clockwise_profile_without_positive_area_is_refused() {
    let cw_square = rectangle([0.0; 2], [1.0; 2]).into_iter().rev();
    assert_matches!(Solid::extrude([cw_square], 1.0, Extrusion { .. }, None), Err(MeshError::Kernel { operation: Operation::Extrude, status: Error::InvalidConstruction }));
}

#[test]
fn revolved_torus_matches_pappus_theorem_and_genus_one() -> Result<(), Failure> {
    let section = rectangle([2.0, -0.5], [1.0; 2]);
    let torus = Solid::revolve([section], BoundedU16::const_new::<64>(), Angle::FULL_TURN, None)?.ok_or(Location::caller())?;
    let props = measure(&torus, UNIT_DENSITY);
    assert_eq!(props.genus, 1);
    assert_abs_diff_eq!(props.mass_properties.mass(), 5.0 * PI, epsilon = 0.05);
    assert_abs_diff_eq!(props.surface_area, 20.0 * PI, epsilon = 0.15);
    Ok(())
}

#[test]
fn point_hull_matches_volume_of_enclosed_box() -> Result<(), Failure> {
    let bounds = Aabb::new(Vector::ZERO, Vector::new(2.0, 3.0, 1.0));
    let hulled = Solid::hull(bounds.vertices().map(Point3::from))?.ok_or(Location::caller())?;
    let properties = measure(&hulled, UNIT_DENSITY).mass_properties;
    assert_abs_diff_eq!(properties.mass(), bounds.volume(), epsilon = 1.0e-10);
    assert_abs_diff_eq!(properties.local_com.to_array(), bounds.center().to_array(), epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn hull_of_separated_solids_spans_gap() -> Result<(), Failure> {
    let [left, right] = [[0.0; 3], [3.0, 0.0, 0.0]].try_map(|origin| cuboid(origin, [1.0; 3]))?;
    let spanned = Solid::hull_solids([&left, &right])?.ok_or(Location::caller())?;
    let properties = measure(&spanned, UNIT_DENSITY).mass_properties;
    assert_abs_diff_eq!(properties.mass(), 4.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(properties.local_com.to_array(), [2.0, 0.5, 0.5], epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn warp_scales_volume_and_refuses_mirror_inversion() -> Result<(), Failure> {
    let unit = cuboid([0.0; 3], [1.0; 3])?;
    let scale = Scale3::new(2.0, 3.0, 4.0);
    let scaled = unit.warp(|point| scale.transform_point(&point), None)?.ok_or(Location::caller())?;
    assert_abs_diff_eq!(volume(&scaled), scale.vector.product(), epsilon = 1.0e-10);

    let inverted = unit.warp(|point| Scale3::new(-1.0, 1.0, 1.0).transform_point(&point), None);
    assert_matches!(inverted, Err(MeshError::Invalid { operation: Operation::Warp, defect: Defect::Inverted }));
    Ok(())
}

// --- [MESH_EXCHANGE]

#[test]
fn import_preserves_oriented_tetrahedron() -> Result<(), Failure> {
    let mesh = tetrahedron()?;
    let solid = Solid::new(&mesh, Import { .. }, None, None)?.ok_or(Location::caller())?;
    assert_abs_diff_eq!(volume(&solid), 4.0 / 3.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn import_refuses_explicit_empty_face_ids() -> Result<(), Failure> {
    let mesh = tetrahedron()?;
    assert_matches!(Solid::new(&mesh, Import { face_id: Some(&[]), .. }, None, None), Err(MeshError::Kernel { operation: Operation::Import, status: Error::FaceIdWrongLength }));
    Ok(())
}

#[test]
fn import_refuses_inverted_single_shell_and_repairs_when_nonzero_rule_given() -> Result<(), Failure> {
    let mut inverted = tetrahedron()?;
    inverted.reverse();
    assert_matches!(Solid::new(&inverted, Import { .. }, None, None), Err(MeshError::Invalid { operation: Operation::Import, defect: Defect::Inverted }));

    let repaired = Solid::new(&inverted, Import { repair: Some(WindingRule::Nonzero), .. }, None, None)?.ok_or(Location::caller())?;
    assert_abs_diff_eq!(volume(&repaired), 4.0 / 3.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn import_refuses_crossing_shells_but_positive_repair_returns_union() -> Result<(), Failure> {
    let displacement = 0.25;
    let shifted = TETRAHEDRON_VERTICES.map(|vertex| vertex + Vector::splat(displacement));
    let offset = TETRAHEDRON_VERTICES.len().strict_cast::<u32>();
    let faces = iter::chain(TETRAHEDRON_FACES, TETRAHEDRON_FACES.map(|face| face.map(|index| index + offset)));
    let crossing = TriMesh::new(iter::chain(TETRAHEDRON_VERTICES, shifted).collect(), faces.collect())?;
    assert_matches!(Solid::new(&crossing, Import { .. }, None, None), Err(MeshError::Invalid { operation: Operation::Import, defect: Defect::SelfIntersecting }));

    let repaired = Solid::new(&crossing, Import { repair: Some(WindingRule::Positive), .. }, None, None)?.ok_or(Location::caller())?;
    let intersection_leg = (-3.0_f64).mul_add(displacement, TETRAHEDRON_VERTICES[1].x);
    assert_abs_diff_eq!(volume(&repaired), (16.0 - intersection_leg.powi(3)) / 6.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn pre_cancelled_import_refuses_valid_mesh() -> Result<(), Failure> {
    let mesh = tetrahedron()?;
    let token = CancelToken::new();
    token.cancel();
    assert_matches!(Solid::new(&mesh, Import { .. }, Some(&token), None), Err(MeshError::Kernel { operation: Operation::Import, status: Error::Cancelled }));
    Ok(())
}

#[test]
fn export_preserves_face_id_provenance() -> Result<(), Failure> {
    let mesh = tetrahedron()?;
    let ids = [BoundedU32::const_new::<7>(), BoundedU32::const_new::<19>(), BoundedU32::const_new::<31>(), BoundedU32::const_new::<43>()];
    let solid = Solid::new(&mesh, Import { face_id: Some(&ids), .. }, None, None)?.ok_or(Location::caller())?;
    let (exported, sources) = solid.export()?;
    assert_eq!(sources.len(), exported.indices().len());
    let face_key = |triangle: Triangle| {
        let mut points = triangle.vertices().map(|vertex| vertex.to_array().map(f64::to_bits));
        let start = points.iter().position_min().unwrap_or_default();
        points.rotate_left(start);
        points
    };
    let actual = iter::zip(exported.triangles().map(face_key), sources.into_iter().map(|source| source.face)).counts();
    let expected = iter::zip(mesh.triangles().map(face_key), ids.map(BoundedU32::get)).counts();
    assert_eq!(actual, expected);
    Ok(())
}

#[test]
fn export_preserves_original_id_provenance() -> Result<(), Failure> {
    let unit = cuboid([0.0; 3], [1.0; 3])?.as_original();
    let id = unit.original().ok_or(Location::caller())?;
    let (trimesh, sources) = unit.export()?;
    assert_eq!(sources.len(), trimesh.indices().len());
    assert!(sources.iter().all(|source| source.original == Some(id)));
    Ok(())
}
