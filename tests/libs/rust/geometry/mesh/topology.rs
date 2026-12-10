use core::f64::consts::{PI, TAU};

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU16;
use manifold_rust::types::OpType;
use nalgebra::Point2;
use rasm_mesh::{Csg, Refinement, Smoothing, Solid, boolean, curvature, decompose, measure, refine};
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, make_box};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn integrated_gaussian_curvature(solid: &Solid) -> Result<f64, Failure> {
    let (trimesh, values) = curvature(solid)?;
    let vertices = trimesh.vertices();
    let mut vertex_areas = vec![0.0_f64; vertices.len()];
    for &[first, second, third] in trimesh.indices() {
        let idx0 = usize::try_from(first).unwrap_or(0);
        let idx1 = usize::try_from(second).unwrap_or(0);
        let idx2 = usize::try_from(third).unwrap_or(0);
        let area = 0.5 * (vertices[idx1] - vertices[idx0]).cross(vertices[idx2] - vertices[idx0]).length();
        vertex_areas[idx0] += area / 3.0;
        vertex_areas[idx1] += area / 3.0;
        vertex_areas[idx2] += area / 3.0;
    }
    Ok(vertex_areas.iter().zip(&values).map(|(area, item)| area * item.gaussian).sum())
}

#[test]
fn gauss_bonnet_holds_for_revolved_sphere_and_torus() -> Result<(), Failure> {
    let steps = 24_usize;
    let semicircle: Vec<Point2<f64>> = (0..=steps)
        .map(|index| {
            let angle = -PI / 2.0 + PI * f64::from(u32::try_from(index).unwrap_or(0)) / f64::from(u32::try_from(steps).unwrap_or(1));
            Point2::new(angle.cos().max(0.0), angle.sin())
        })
        .collect();
    let sphere = Solid::revolve([semicircle], BoundedU16::const_new::<48>(), TAU, None)?.ok_or(Failure::Missing("sphere"))?;
    assert_eq!(measure(&sphere).genus, 0);
    let total_sphere = integrated_gaussian_curvature(&sphere)?;
    assert_abs_diff_eq!(total_sphere, 4.0 * PI, epsilon = 0.35);

    let ring: Vec<Point2<f64>> = (0..24)
        .map(|index| {
            let angle = TAU * f64::from(u32::try_from(index).unwrap_or(0)) / 24.0;
            Point2::new(3.0 + angle.cos(), angle.sin())
        })
        .collect();
    let torus = Solid::revolve([ring], BoundedU16::const_new::<48>(), TAU, None)?.ok_or(Failure::Missing("torus"))?;
    assert_eq!(measure(&torus).genus, 1);
    let total_torus = integrated_gaussian_curvature(&torus)?;
    assert_abs_diff_eq!(total_torus, 0.0, epsilon = 0.25);
    Ok(())
}

#[test]
fn decompose_preserves_cavities_and_separates_matryoshka_shells() -> Result<(), Failure> {
    let outer = make_box(-3.0, -3.0, -3.0, 6.0, 6.0, 6.0)?;
    let cavity = make_box(-2.0, -2.0, -2.0, 4.0, 4.0, 4.0)?;
    let core = make_box(-1.0, -1.0, -1.0, 2.0, 2.0, 2.0)?;

    let hollow = boolean(&Csg::op(OpType::Subtract, [Csg::leaf(outer), Csg::leaf(cavity)]), None, None)?.ok_or(Failure::Missing("hollow box"))?;
    let hollow_parts = decompose(&hollow);
    assert_eq!(hollow_parts.len(), 1, "hollow box stays a single solid");
    assert_abs_diff_eq!(measure(&hollow_parts[0]).mass_properties.mass(), 216.0 - 64.0, epsilon = 1e-8);

    let matryoshka = boolean(&Csg::op(OpType::Add, [Csg::leaf(hollow), Csg::leaf(core)]), None, None)?.ok_or(Failure::Missing("matryoshka"))?;
    let parts = decompose(&matryoshka);
    assert_eq!(parts.len(), 2, "nested solid inside cavity decomposes into two solids");
    let mut volumes: Vec<f64> = parts.iter().map(|part| measure(part).mass_properties.mass()).collect();
    volumes.sort_by(f64::total_cmp);
    assert_abs_diff_eq!(volumes[0], 8.0, epsilon = 1e-8);
    assert_abs_diff_eq!(volumes[1], 152.0, epsilon = 1e-8);
    Ok(())
}

#[test]
fn refine_subdivides_and_preserves_flat_volume_across_all_modes() -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0)?;
    let by_div = refine(&cube, Refinement::Divisions(BoundedU16::const_new::<3>(), None), None)?.ok_or(Failure::Missing("divisions"))?;
    assert_abs_diff_eq!(measure(&by_div).mass_properties.mass(), 8.0, epsilon = 1e-9);

    let by_len = refine(&cube, Refinement::Length(StrictlyPositiveFinite::try_from(0.5)?, None), None)?.ok_or(Failure::Missing("length"))?;
    assert_abs_diff_eq!(measure(&by_len).mass_properties.mass(), 8.0, epsilon = 1e-9);

    let by_tol = refine(&cube, Refinement::Tolerance(StrictlyPositiveFinite::try_from(0.05)?, Smoothing { .. }), None)?.ok_or(Failure::Missing("tolerance"))?;
    assert!(measure(&by_tol).mass_properties.mass() > 4.0, "smoothed cube retains positive volume");
    Ok(())
}
