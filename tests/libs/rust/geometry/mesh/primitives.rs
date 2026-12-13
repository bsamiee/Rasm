use core::f64::consts::{FRAC_PI_2, PI};
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use bounded_integer::{BoundedU16, BoundedU32};
use itertools::Itertools as _;
use manifold_rust::cancel::CancelToken;
use manifold_rust::types::{Error, WindingRule};
use nalgebra::{Point2, Point3, Scale2};
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_mesh::{Defect, Extrusion, Import, MeshError, Operation, Solid, Taper, as_original, export, measure, original, warp};
use rstest::rstest;
use uom::si::angle::radian;
use uom::si::f64::Angle;

use crate::fixtures::{Failure, Missing, make_box, rect_profile};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn extruded_box_matches_analytic_mass_area_com_and_inertia_tensor() -> Result<(), Failure> {
    let (width, depth, height) = (2.0, 3.0, 4.0);
    let solid = Solid::extrude([rect_profile(width, depth)], height, Extrusion { .. }, None)?.ok_or(Failure::Missing(Missing::Box))?;
    let props = measure(&solid);
    let mass = width * depth * height;
    assert_abs_diff_eq!(props.mass_properties.mass(), mass, epsilon = 1.0e-10);
    let surface = 2.0 * height.mul_add(width, depth.mul_add(height, width * depth));
    assert_abs_diff_eq!(props.surface_area, surface, epsilon = 1.0e-10);
    assert_eq!(props.genus, 0);
    let com = props.mass_properties.local_com;
    assert_abs_diff_eq!([com.x, com.y, com.z].as_slice(), [1.0, 1.5, 2.0].as_slice(), epsilon = 1.0e-10);
    let inertia = props.mass_properties.principal_inertia();
    let got = [inertia.x, inertia.y, inertia.z].into_iter().sorted_by(f64::total_cmp).collect_vec();
    let want = [mass * depth.mul_add(depth, width * width) / 12.0, mass * height.mul_add(height, width * width) / 12.0, mass * height.mul_add(height, depth * depth) / 12.0]
        .into_iter()
        .sorted_by(f64::total_cmp)
        .collect_vec();
    assert_abs_diff_eq!(got.as_slice(), want.as_slice(), epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::pyramid(0.0, 4.0 / 3.0)]
#[case::frustum(0.5, 7.0 / 3.0)]
fn tapered_extrusion_matches_frustum_volume_formula(#[case] factor: f64, #[case] expected_volume: f64) -> Result<(), Failure> {
    let taper = Taper::try_new(Scale2::new(factor, factor))?;
    let solid = Solid::extrude([rect_profile(2.0, 2.0)], 1.0, Extrusion { scale_top: Some(taper), .. }, None)?.ok_or(Failure::Missing(Missing::Tapered))?;
    assert_abs_diff_eq!(measure(&solid).mass_properties.mass(), expected_volume, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn twisted_extrusion_converges_to_cavalieri_volume() -> Result<(), Failure> {
    let centered = [Point2::new(-1.0, -0.5), Point2::new(1.0, -0.5), Point2::new(1.0, 0.5), Point2::new(-1.0, 0.5)];
    let coarse = Solid::extrude([centered], 3.0, Extrusion { n_divisions: 24, twist: Angle::new::<radian>(FRAC_PI_2), .. }, None)?.ok_or(Failure::Missing(Missing::CoarseTwist))?;
    let fine = Solid::extrude([centered], 3.0, Extrusion { n_divisions: 96, twist: Angle::new::<radian>(FRAC_PI_2), .. }, None)?.ok_or(Failure::Missing(Missing::FineTwist))?;
    let err_coarse = (measure(&coarse).mass_properties.mass() - 6.0).abs();
    let err_fine = (measure(&fine).mass_properties.mass() - 6.0).abs();
    assert!(err_fine < 0.05 && err_fine < err_coarse / 3.0, "twisted prism converges to Cavalieri volume 6.0: coarse_err={err_coarse} fine_err={err_fine}");
    Ok(())
}

#[test]
fn negative_height_extrusion_preserves_volume_and_reflects_centroid() -> Result<(), Failure> {
    let downward = Solid::extrude([rect_profile(2.0, 1.0)], -3.0, Extrusion { .. }, None)?.ok_or(Failure::Missing(Missing::Downward))?;
    let props = measure(&downward);
    assert_abs_diff_eq!(props.mass_properties.mass(), 6.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(props.mass_properties.local_com.z, -1.5, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn clockwise_profile_without_positive_area_is_refused() {
    let cw_square = [Point2::new(0.0, 0.0), Point2::new(0.0, 1.0), Point2::new(1.0, 1.0), Point2::new(1.0, 0.0)];
    assert_matches!(Solid::extrude([cw_square], 1.0, Extrusion { .. }, None), Err(MeshError::Kernel { operation: Operation::Extrude, status: Error::InvalidConstruction }));
}

#[test]
fn revolved_torus_matches_pappus_theorem_and_genus_one() -> Result<(), Failure> {
    let section = [Point2::new(2.0, -0.5), Point2::new(3.0, -0.5), Point2::new(3.0, 0.5), Point2::new(2.0, 0.5)];
    let torus = Solid::revolve([section], BoundedU16::const_new::<64>(), Angle::FULL_TURN, None)?.ok_or(Failure::Missing(Missing::Torus))?;
    let props = measure(&torus);
    assert_eq!(props.genus, 1);
    assert_abs_diff_eq!(props.mass_properties.mass(), 5.0 * PI, epsilon = 0.05);
    assert_abs_diff_eq!(props.surface_area, 20.0 * PI, epsilon = 0.15);
    Ok(())
}

#[test]
fn point_hull_matches_volume_of_enclosed_box() -> Result<(), Failure> {
    let corners = [
        Point3::new(0.0, 0.0, 0.0),
        Point3::new(2.0, 0.0, 0.0),
        Point3::new(2.0, 3.0, 0.0),
        Point3::new(0.0, 3.0, 0.0),
        Point3::new(0.0, 0.0, 1.0),
        Point3::new(2.0, 0.0, 1.0),
        Point3::new(2.0, 3.0, 1.0),
        Point3::new(0.0, 3.0, 1.0),
    ];
    let hulled = Solid::hull(corners)?.ok_or(Failure::Missing(Missing::PointHull))?;
    let properties = measure(&hulled).mass_properties;
    assert_abs_diff_eq!(properties.mass(), 6.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(properties.local_com.to_array().as_slice(), [1.0, 1.5, 0.5].as_slice(), epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn hull_of_separated_solids_spans_gap() -> Result<(), Failure> {
    let left = make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;
    let right = make_box(3.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;
    let spanned = Solid::hull_solids([&left, &right])?.ok_or(Failure::Missing(Missing::SolidHull))?;
    let properties = measure(&spanned).mass_properties;
    assert_abs_diff_eq!(properties.mass(), 4.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(properties.local_com.to_array().as_slice(), [2.0, 0.5, 0.5].as_slice(), epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn import_preserves_oriented_tetrahedron() -> Result<(), Failure> {
    let mesh = tetrahedron([[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]])?;
    let solid = Solid::new(&mesh, Import { .. }, None, None)?.ok_or(Failure::Missing(Missing::OutwardTetrahedron))?;
    assert_abs_diff_eq!(measure(&solid).mass_properties.mass(), 4.0 / 3.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn import_refuses_inverted_single_shell_and_repairs_when_nonzero_rule_given() -> Result<(), Failure> {
    let inverted = tetrahedron([[0, 1, 2], [0, 3, 1], [0, 2, 3], [1, 3, 2]])?;
    assert_matches!(Solid::new(&inverted, Import { .. }, None, None), Err(MeshError::Invalid { operation: Operation::Import, defect: Defect::Inverted }));

    let repaired = Solid::new(&inverted, Import { repair: Some(WindingRule::Nonzero), .. }, None, None)?.ok_or(Failure::Missing(Missing::RepairedTetrahedron))?;
    assert_abs_diff_eq!(measure(&repaired).mass_properties.mass(), 4.0 / 3.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn import_refuses_crossing_shells_but_positive_repair_returns_union() -> Result<(), Failure> {
    let first = [Vector::ZERO, Vector::new(2.0, 0.0, 0.0), Vector::new(0.0, 2.0, 0.0), Vector::new(0.0, 0.0, 2.0)];
    let vertices = iter::chain(first, first.map(|vertex| vertex + Vector::splat(0.25))).collect();
    let indices = [[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]];
    let crossing =
        TriMesh::new(vertices, iter::chain(indices, indices.map(|triangle| triangle.map(|index| index + 4))).collect()).map_err(|source| MeshError::Mesh { operation: Operation::Import, source })?;
    assert_matches!(Solid::new(&crossing, Import { .. }, None, None), Err(MeshError::Invalid { operation: Operation::Import, defect: Defect::SelfIntersecting }));

    let repaired = Solid::new(&crossing, Import { repair: Some(WindingRule::Positive), .. }, None, None)?.ok_or(Failure::Missing(Missing::RepairedCrossingShells))?;
    assert_abs_diff_eq!(measure(&repaired).mass_properties.mass(), (16.0 - 1.25_f64.powi(3)) / 6.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn import_refuses_explicit_empty_face_ids() -> Result<(), Failure> {
    let mesh = tetrahedron([[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]])?;
    assert_matches!(Solid::new(&mesh, Import { face_id: Some(&[]), .. }, None, None), Err(MeshError::Kernel { operation: Operation::Import, status: Error::FaceIdWrongLength }));
    Ok(())
}

#[test]
fn warp_scales_volume_and_refuses_mirror_inversion() -> Result<(), Failure> {
    let unit = Solid::extrude([rect_profile(1.0, 1.0)], 1.0, Extrusion { .. }, None)?.ok_or(Failure::Missing(Missing::Unit))?;
    let scaled = warp(&unit, |point| Point3::new(point.x * 2.0, point.y * 3.0, point.z * 4.0), None)?.ok_or(Failure::Missing(Missing::Scaled))?;
    assert_abs_diff_eq!(measure(&scaled).mass_properties.mass(), 24.0, epsilon = 1.0e-10);

    let inverted = warp(&unit, |point| Point3::new(-point.x, point.y, point.z), None);
    assert_matches!(inverted, Err(MeshError::Invalid { operation: Operation::Warp, defect: Defect::Inverted }));
    Ok(())
}

#[test]
fn export_preserves_face_id_provenance() -> Result<(), Failure> {
    let mesh = tetrahedron([[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]])?;
    let ids = [BoundedU32::const_new::<7>(), BoundedU32::const_new::<19>(), BoundedU32::const_new::<31>(), BoundedU32::const_new::<43>()];
    let solid = Solid::new(&mesh, Import { face_id: Some(&ids), .. }, None, None)?.ok_or(Failure::Missing(Missing::TaggedTetrahedron))?;
    let (exported, sources) = export(&solid)?;
    assert_eq!(sources.len(), exported.indices().len());
    let face_key = |surface: &TriMesh, triangle: [u32; 3]| triangle.map(|vertex| surface.vertices()[vertex.strict_cast::<usize>()].to_array().map(f64::to_bits)).into_iter().sorted().collect_vec();
    let actual = iter::zip(exported.indices(), sources).map(|(&triangle, source)| (face_key(&exported, triangle), source.face)).sorted().collect_vec();
    let expected = iter::zip(mesh.indices(), ids).map(|(&triangle, id)| (face_key(&mesh, triangle), id.get())).sorted().collect_vec();
    assert_eq!(actual, expected);
    Ok(())
}

#[test]
fn export_preserves_original_id_provenance() -> Result<(), Failure> {
    let unit = as_original(&make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?);
    let id = original(&unit).ok_or(Failure::Missing(Missing::OriginalId))?;
    let (trimesh, sources) = export(&unit)?;
    assert_eq!(sources.len(), trimesh.indices().len());
    assert_eq!(sources.into_iter().map(|source| source.original).counts(), iter::once((Some(id), trimesh.indices().len())).collect());
    Ok(())
}

#[test]
fn pre_cancelled_import_refuses_valid_mesh() -> Result<(), Failure> {
    let mesh = tetrahedron([[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]])?;
    let token = CancelToken::new();
    token.cancel();
    assert_matches!(Solid::new(&mesh, Import { .. }, Some(&token), None), Err(MeshError::Kernel { operation: Operation::Import, status: Error::Cancelled }));
    Ok(())
}

fn tetrahedron(indices: [[u32; 3]; 4]) -> Result<TriMesh, Failure> {
    TriMesh::new(vec![Vector::ZERO, Vector::new(2.0, 0.0, 0.0), Vector::new(0.0, 2.0, 0.0), Vector::new(0.0, 0.0, 2.0)], indices.to_vec())
        .map_err(|source| MeshError::Mesh { operation: Operation::Import, source }.into())
}
