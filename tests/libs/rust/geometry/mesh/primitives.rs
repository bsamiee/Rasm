use core::f64::consts::{FRAC_PI_2, PI};
use core::panic::Location;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use bounded_integer::{BoundedU16, BoundedU32};
use itertools::Itertools as _;
use manifold_rust::cancel::CancelToken;
use manifold_rust::types::{Error, WindingRule};
use nalgebra::{Point3, Scale2};
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::{TriMesh, TriMeshBuilderError, Triangle};
use rasm_mesh::measures::measure;
use rasm_mesh::{Defect, Extrusion, Import, MeshError, Operation, Solid, Taper};
use rstest::rstest;
use uom::si::angle::radian;
use uom::si::f64::Angle;

use crate::errors::Failure;
use crate::fixtures::{cuboid, rectangle};

// --- [CONSTANTS] -----------------------------------------------------------------------

const TETRAHEDRON_VERTICES: [Vector; 4] = [Vector::ZERO, Vector::new(2.0, 0.0, 0.0), Vector::new(0.0, 2.0, 0.0), Vector::new(0.0, 0.0, 2.0)];
const TETRAHEDRON_FACES: [[u32; 3]; 4] = [[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]];

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn extruded_box_matches_analytic_mass_area_com_and_inertia_tensor() -> Result<(), Failure> {
    let (width, depth, height) = (2.0, 3.0, 4.0);
    let solid = cuboid([0.0; 3], [width, depth, height])?;
    let props = measure(&solid);
    let mass = width * depth * height;
    assert_abs_diff_eq!(props.mass_properties.mass(), mass, epsilon = 1.0e-10);
    let surface = 2.0 * height.mul_add(width, depth.mul_add(height, width * depth));
    assert_abs_diff_eq!(props.surface_area, surface, epsilon = 1.0e-10);
    assert_eq!(props.genus, 0);
    assert_abs_diff_eq!(props.mass_properties.local_com.to_array(), [width, depth, height].map(|side| side / 2.0), epsilon = 1.0e-10);
    let mut got = props.mass_properties.principal_inertia().to_array();
    let mut want = [(width, depth), (width, height), (depth, height)].map(|(first, second)| mass * first.mul_add(first, second * second) / 12.0);
    got.sort_unstable_by(f64::total_cmp);
    want.sort_unstable_by(f64::total_cmp);
    assert_abs_diff_eq!(got, want, epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::pyramid(0.0, 4.0 / 3.0)]
#[case::frustum(0.5, 7.0 / 3.0)]
fn tapered_extrusion_matches_frustum_volume_formula(#[case] factor: f64, #[case] expected_volume: f64) -> Result<(), Failure> {
    let taper = Taper::try_new(Scale2::new(factor, factor))?;
    let solid = Solid::extrude([rectangle([0.0; 2], [2.0; 2])], 1.0, Extrusion { scale_top: Some(taper), .. }, None)?.ok_or(Location::caller())?;
    assert_abs_diff_eq!(measure(&solid).mass_properties.mass(), expected_volume, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn twisted_extrusion_converges_to_cavalieri_volume() -> Result<(), Failure> {
    let centered = rectangle([-1.0, -0.5], [2.0, 1.0]);
    let [err_coarse, err_fine] = [24, 96].try_map(|n_divisions| -> Result<_, Failure> {
        let solid = Solid::extrude([centered], 3.0, Extrusion { n_divisions, twist: Angle::new::<radian>(FRAC_PI_2), .. }, None)?.ok_or(Location::caller())?;
        Ok((measure(&solid).mass_properties.mass() - 6.0).abs())
    })?;
    assert!(err_fine < 0.05 && err_fine < err_coarse / 3.0, "twisted prism converges to Cavalieri volume 6.0: coarse_err={err_coarse} fine_err={err_fine}");
    Ok(())
}

#[test]
fn negative_height_extrusion_preserves_volume_and_reflects_centroid() -> Result<(), Failure> {
    let downward = cuboid([0.0; 3], [2.0, 1.0, -3.0])?;
    let props = measure(&downward);
    assert_abs_diff_eq!(props.mass_properties.mass(), 6.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(props.mass_properties.local_com.z, -1.5, epsilon = 1.0e-10);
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
    let props = measure(&torus);
    assert_eq!(props.genus, 1);
    assert_abs_diff_eq!(props.mass_properties.mass(), 5.0 * PI, epsilon = 0.05);
    assert_abs_diff_eq!(props.surface_area, 20.0 * PI, epsilon = 0.15);
    Ok(())
}

#[test]
fn point_hull_matches_volume_of_enclosed_box() -> Result<(), Failure> {
    let corners = Aabb::new(Vector::ZERO, Vector::new(2.0, 3.0, 1.0)).vertices().map(|point| Point3::from(point.to_array()));
    let hulled = Solid::hull(corners)?.ok_or(Location::caller())?;
    let properties = measure(&hulled).mass_properties;
    assert_abs_diff_eq!(properties.mass(), 6.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(properties.local_com.to_array(), [1.0, 1.5, 0.5], epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn hull_of_separated_solids_spans_gap() -> Result<(), Failure> {
    let [left, right] = [[0.0; 3], [3.0, 0.0, 0.0]].try_map(|origin| cuboid(origin, [1.0; 3]))?;
    let spanned = Solid::hull_solids([&left, &right])?.ok_or(Location::caller())?;
    let properties = measure(&spanned).mass_properties;
    assert_abs_diff_eq!(properties.mass(), 4.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(properties.local_com.to_array(), [2.0, 0.5, 0.5], epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn import_preserves_oriented_tetrahedron() -> Result<(), Failure> {
    let mesh = tetrahedron()?;
    let solid = Solid::new(&mesh, Import { .. }, None, None)?.ok_or(Location::caller())?;
    assert_abs_diff_eq!(measure(&solid).mass_properties.mass(), 4.0 / 3.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn import_refuses_inverted_single_shell_and_repairs_when_nonzero_rule_given() -> Result<(), Failure> {
    let mut inverted = tetrahedron()?;
    inverted.reverse();
    assert_matches!(Solid::new(&inverted, Import { .. }, None, None), Err(MeshError::Invalid { operation: Operation::Import, defect: Defect::Inverted }));

    let repaired = Solid::new(&inverted, Import { repair: Some(WindingRule::Nonzero), .. }, None, None)?.ok_or(Location::caller())?;
    assert_abs_diff_eq!(measure(&repaired).mass_properties.mass(), 4.0 / 3.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn import_refuses_crossing_shells_but_positive_repair_returns_union() -> Result<(), Failure> {
    let shifted = TETRAHEDRON_VERTICES.map(|vertex| vertex + Vector::splat(0.25));
    let offset = TETRAHEDRON_VERTICES.len().strict_cast::<u32>();
    let faces = iter::chain(TETRAHEDRON_FACES, TETRAHEDRON_FACES.map(|face| face.map(|index| index + offset)));
    let crossing = TriMesh::new(iter::chain(TETRAHEDRON_VERTICES, shifted).collect(), faces.collect())?;
    assert_matches!(Solid::new(&crossing, Import { .. }, None, None), Err(MeshError::Invalid { operation: Operation::Import, defect: Defect::SelfIntersecting }));

    let repaired = Solid::new(&crossing, Import { repair: Some(WindingRule::Positive), .. }, None, None)?.ok_or(Location::caller())?;
    assert_abs_diff_eq!(measure(&repaired).mass_properties.mass(), (16.0 - 1.25_f64.powi(3)) / 6.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn import_refuses_explicit_empty_face_ids() -> Result<(), Failure> {
    let mesh = tetrahedron()?;
    assert_matches!(Solid::new(&mesh, Import { face_id: Some(&[]), .. }, None, None), Err(MeshError::Kernel { operation: Operation::Import, status: Error::FaceIdWrongLength }));
    Ok(())
}

#[test]
fn warp_scales_volume_and_refuses_mirror_inversion() -> Result<(), Failure> {
    let unit = cuboid([0.0; 3], [1.0; 3])?;
    let scaled = unit.warp(|point| Point3::new(point.x * 2.0, point.y * 3.0, point.z * 4.0), None)?.ok_or(Location::caller())?;
    assert_abs_diff_eq!(measure(&scaled).mass_properties.mass(), 24.0, epsilon = 1.0e-10);

    let inverted = unit.warp(|point| Point3::new(-point.x, point.y, point.z), None);
    assert_matches!(inverted, Err(MeshError::Invalid { operation: Operation::Warp, defect: Defect::Inverted }));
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
        points.sort_unstable();
        points
    };
    let actual = iter::zip(exported.triangles().map(face_key), sources.into_iter().map(|source| source.face)).sorted_unstable().collect_vec();
    let expected = iter::zip(mesh.triangles().map(face_key), ids.map(BoundedU32::get)).sorted_unstable().collect_vec();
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

#[test]
fn pre_cancelled_import_refuses_valid_mesh() -> Result<(), Failure> {
    let mesh = tetrahedron()?;
    let token = CancelToken::new();
    token.cancel();
    assert_matches!(Solid::new(&mesh, Import { .. }, Some(&token), None), Err(MeshError::Kernel { operation: Operation::Import, status: Error::Cancelled }));
    Ok(())
}

fn tetrahedron() -> Result<TriMesh, TriMeshBuilderError> { TriMesh::new(TETRAHEDRON_VERTICES.into(), TETRAHEDRON_FACES.into()) }
