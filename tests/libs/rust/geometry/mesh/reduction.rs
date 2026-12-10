use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU16;
use meshopt::SimplifyVertex;
use nalgebra::Point3;
use rasm_mesh::{Cloud, Reduction, Refinement, Simplifier, export, measure, reduce, reduce_points, refine, simplify};
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, make_box};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn simplify_collapses_subdivided_flat_cube_preserving_exact_volume() -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0)?;
    let dense = refine(&cube, Refinement::Divisions(BoundedU16::const_new::<4>(), None), None)?.ok_or(Failure::Missing("refined"))?;
    let (dense_mesh, _) = export(&dense)?;
    assert!(dense_mesh.indices().len() > 100, "subdivided cube has many triangles");

    let cleaned = simplify(&dense, Some(StrictlyPositiveFinite::try_from(1e-4)?), None)?.ok_or(Failure::Missing("simplified"))?;
    let (clean_mesh, _) = export(&cleaned)?;
    assert_eq!(clean_mesh.indices().len(), 12, "flat cube simplifies back to 12 triangles");
    assert_abs_diff_eq!(measure(&cleaned).mass_properties.mass(), 8.0, epsilon = 1e-9);
    Ok(())
}

#[test]
fn reduce_respects_locked_vertices_and_target_error_for_topology_and_sloppy() -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0)?;
    let dense = refine(&cube, Refinement::Divisions(BoundedU16::const_new::<4>(), None), None)?.ok_or(Failure::Missing("refined"))?;
    let (dense_mesh, _) = export(&dense)?;
    let locked_pos = dense_mesh.vertices()[0];
    let error_limit = StrictlyPositiveFinite::try_from(0.05)?;

    let (topo_mesh, topo_err) = reduce(
        Reduction { target_error: Some(error_limit), triangles: 24, simplifier: Simplifier::Topology(meshopt::SimplifyOptions::empty()) },
        |index| if index == 0 { SimplifyVertex::Lock } else { SimplifyVertex::None },
        &dense_mesh,
    )?
    .ok_or(Failure::Missing("topology reduced"))?;
    assert!(topo_mesh.indices().len() < dense_mesh.indices().len());
    assert!(topo_err <= 0.05 + 1e-5, "error bound respected: {topo_err}");
    assert!(topo_mesh.vertices().iter().any(|vertex| (*vertex - locked_pos).length() < 1e-12), "locked vertex position preserved");

    let (sloppy_mesh, _) = reduce(
        Reduction { target_error: Some(error_limit), triangles: 24, simplifier: Simplifier::Sloppy },
        |_| SimplifyVertex::None,
        &dense_mesh,
    )?
    .ok_or(Failure::Missing("sloppy reduced"))?;
    assert!(sloppy_mesh.indices().len() < dense_mesh.indices().len());
    Ok(())
}

#[test]
fn reduce_points_handles_empty_plain_and_colored_clouds() {
    assert!(reduce_points(Cloud::Plain(&[]), 10).is_empty());

    let plain: Vec<Point3<f64>> = (0..64)
        .map(|index| {
            let val = f64::from(index);
            Point3::new(val * 0.1, (val * 0.3).sin(), (val * 0.2).cos())
        })
        .collect();
    let kept_plain = reduce_points(Cloud::Plain(&plain), 16);
    assert!(!kept_plain.is_empty() && kept_plain.len() <= 16);
    assert!(kept_plain.iter().all(|&index| usize::try_from(index).is_ok_and(|slot| slot < plain.len())));

    let colored: Vec<(Point3<f64>, [f32; 3])> = plain.into_iter().enumerate().map(|(idx, pt)| (pt, [if idx % 2 == 0 { 1.0 } else { 0.0 }, 0.5, 0.2])).collect();
    let kept_colored = reduce_points(Cloud::Colored { points: &colored, color_weight: 0.5 }, 12);
    assert!(!kept_colored.is_empty() && kept_colored.len() <= 12);
}
