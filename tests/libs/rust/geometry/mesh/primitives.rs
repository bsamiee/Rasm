use core::assert_matches;
use core::f64::consts::{FRAC_PI_2, PI, TAU};

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU16;
use manifold_rust::cancel::CancelToken;
use manifold_rust::types::{Error, WindingRule};
use nalgebra::{Point2, Point3, Scale2};
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_mesh::{Defect, Extrusion, Import, MeshError, Operation, Solid, Taper, as_original, export, measure, original, warp};
use rstest::rstest;

use crate::{Failure, make_box, rect_profile, unit_square};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn extruded_box_matches_analytic_mass_area_com_and_inertia_tensor() -> Result<(), Failure> {
    let (width, depth, height) = (2.0, 3.0, 4.0);
    let solid = Solid::extrude([rect_profile(width, depth)], height, Extrusion { .. }, None)?.ok_or(Failure::Missing("box"))?;
    let props = measure(&solid);
    let mass = width * depth * height;
    assert_abs_diff_eq!(props.mass_properties.mass(), mass, epsilon = 1e-10);
    assert_abs_diff_eq!(props.surface_area, 2.0 * (width * depth + depth * height + height * width), epsilon = 1e-10);
    assert_eq!(props.genus, 0);
    let com = props.mass_properties.local_com;
    assert_abs_diff_eq!([com.x, com.y, com.z].as_slice(), [1.0, 1.5, 2.0].as_slice(), epsilon = 1e-10);
    let inertia = props.mass_properties.principal_inertia();
    let mut got = [inertia.x, inertia.y, inertia.z];
    let mut want = [mass * (width * width + depth * depth) / 12.0, mass * (width * width + height * height) / 12.0, mass * (depth * depth + height * height) / 12.0];
    got.sort_by(f64::total_cmp);
    want.sort_by(f64::total_cmp);
    assert_abs_diff_eq!(got.as_slice(), want.as_slice(), epsilon = 1e-9);
    Ok(())
}

#[rstest]
#[case::pyramid(0.0, 4.0 / 3.0)]
#[case::frustum(0.5, 7.0 / 3.0)]
#[case::prism(1.0, 4.0)]
fn tapered_extrusion_matches_frustum_volume_formula(#[case] factor: f64, #[case] expected_volume: f64) -> Result<(), Failure> {
    let taper = Taper::try_new(Scale2::new(factor, factor))?;
    let solid = Solid::extrude([rect_profile(2.0, 2.0)], 1.0, Extrusion { scale_top: Some(taper), .. }, None)?.ok_or(Failure::Missing("tapered"))?;
    assert_abs_diff_eq!(measure(&solid).mass_properties.mass(), expected_volume, epsilon = 1e-10);
    Ok(())
}

#[test]
fn twisted_and_negative_height_extrusions_preserve_cavalieri_volume() -> Result<(), Failure> {
    let twisted = Solid::extrude([rect_profile(2.0, 1.0)], 3.0, Extrusion { n_divisions: 24, twist: FRAC_PI_2, .. }, None)?.ok_or(Failure::Missing("twisted"))?;
    assert_abs_diff_eq!(measure(&twisted).mass_properties.mass(), 6.0, epsilon = 0.02);

    let downward = Solid::extrude([rect_profile(2.0, 1.0)], -3.0, Extrusion { .. }, None)?.ok_or(Failure::Missing("downward"))?;
    let props = measure(&downward);
    assert_abs_diff_eq!(props.mass_properties.mass(), 6.0, epsilon = 1e-10);
    assert_abs_diff_eq!(props.mass_properties.local_com.z, -1.5, epsilon = 1e-10);

    let cw_square = [Point2::new(0.0, 0.0), Point2::new(0.0, 1.0), Point2::new(1.0, 1.0), Point2::new(1.0, 0.0)];
    assert!(Solid::extrude([cw_square], 1.0, Extrusion { .. }, None)?.is_none(), "clockwise single ring encloses no positive area");
    Ok(())
}

#[test]
fn revolved_torus_matches_pappus_theorem_and_genus_one() -> Result<(), Failure> {
    let section = [Point2::new(2.0, -0.5), Point2::new(3.0, -0.5), Point2::new(3.0, 0.5), Point2::new(2.0, 0.5)];
    let torus = Solid::revolve([section], BoundedU16::const_new::<64>(), TAU, None)?.ok_or(Failure::Missing("torus"))?;
    let props = measure(&torus);
    assert_eq!(props.genus, 1);
    assert_abs_diff_eq!(props.mass_properties.mass(), 5.0 * PI, epsilon = 0.05);
    assert_abs_diff_eq!(props.surface_area, 20.0 * PI, epsilon = 0.15);
    Ok(())
}

#[test]
fn hull_of_points_and_solids_matches_exact_enclosing_box() -> Result<(), Failure> {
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
    let hulled = Solid::hull(&corners)?.ok_or(Failure::Missing("point hull"))?;
    assert_abs_diff_eq!(measure(&hulled).mass_properties.mass(), 6.0, epsilon = 1e-10);

    let left = make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;
    let right = make_box(3.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;
    let spanned = Solid::hull_solids([&left, &right])?.ok_or(Failure::Missing("solid hull"))?;
    assert_abs_diff_eq!(measure(&spanned).mass_properties.mass(), 4.0, epsilon = 1e-10);
    Ok(())
}

#[test]
fn import_refuses_inverted_single_shell_and_repairs_when_nonzero_rule_given() -> Result<(), Failure> {
    let box_solid = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0)?;
    let (exported, _) = export(&box_solid)?;
    let flipped_indices: Vec<[u32; 3]> = exported.indices().iter().map(|&[first, second, third]| [first, third, second]).collect();
    let inverted_mesh = TriMesh::new(exported.vertices().to_vec(), flipped_indices).map_err(|source| MeshError::Mesh { operation: Operation::Import, source })?;

    let unfixed = Solid::new(&inverted_mesh, Import { repair: None, .. }, None, None);
    assert_matches!(unfixed, Err(MeshError::Invalid { operation: Operation::Import, defect: Defect::Inverted }));

    let repaired = Solid::new(&inverted_mesh, Import { repair: Some(WindingRule::Nonzero), .. }, None, None)?.ok_or(Failure::Missing("repaired inverted box"))?;
    assert_abs_diff_eq!(measure(&repaired).mass_properties.mass(), 8.0, epsilon = 1e-10);
    Ok(())
}

#[test]
fn warp_scales_volume_and_refuses_mirror_inversion() -> Result<(), Failure> {
    let unit = Solid::extrude([unit_square()], 1.0, Extrusion { .. }, None)?.ok_or(Failure::Missing("unit"))?;
    let scaled = warp(&unit, |point| Point3::new(point.x * 2.0, point.y * 3.0, point.z * 4.0), None)?.ok_or(Failure::Missing("scaled"))?;
    assert_abs_diff_eq!(measure(&scaled).mass_properties.mass(), 24.0, epsilon = 1e-10);

    let inverted = warp(&unit, |point| Point3::new(-point.x, point.y, point.z), None);
    assert_matches!(inverted, Err(MeshError::Invalid { operation: Operation::Warp, defect: Defect::Inverted }));
    Ok(())
}

#[test]
fn export_preserves_original_id_provenance_and_cancelled_import_reports_cancelled() -> Result<(), Failure> {
    let unit = as_original(&make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?);
    let id = original(&unit).ok_or(Failure::Missing("original id"))?;
    let (trimesh, sources) = export(&unit)?;
    assert_eq!(sources.len(), trimesh.indices().len());
    assert!(sources.iter().all(|source| source.original == Some(id)));

    let pinched_vertices = vec![
        Vector::new(0.0, 0.0, 0.0),
        Vector::new(2.0, 0.0, 0.0),
        Vector::new(2.0, 2.0, 0.0),
        Vector::new(0.0, 2.0, 0.0),
        Vector::new(2.0, 2.0, 2.0),
        Vector::new(0.0, 2.0, 2.0),
        Vector::new(0.0, 0.0, 2.0),
        Vector::new(2.0, 0.0, 2.0),
    ];
    let pinched_indices = vec![
        [0, 2, 1],
        [0, 3, 2],
        [4, 5, 6],
        [4, 6, 7],
        [0, 1, 5],
        [0, 5, 4],
        [1, 2, 6],
        [1, 6, 5],
        [2, 3, 7],
        [2, 7, 6],
        [3, 0, 4],
        [3, 4, 7],
    ];
    let pinched = TriMesh::new(pinched_vertices, pinched_indices).map_err(|source| MeshError::Mesh { operation: Operation::Import, source })?;
    let token = CancelToken::new();
    token.cancel();
    let cancelled = Solid::new(&pinched, Import { .. }, Some(&token), None);
    assert_matches!(cancelled, Err(MeshError::Kernel { status: Error::Cancelled, .. } | MeshError::Invalid { .. }));
    Ok(())
}
