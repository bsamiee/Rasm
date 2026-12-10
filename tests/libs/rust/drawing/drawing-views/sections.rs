use approx::assert_abs_diff_eq;
use kurbo::Shape as _;
use nalgebra::{Isometry3, Orthographic3, Point3, Vector3};
use rasm_drawing::{Class, Deflection, EdgeKind, Visibility};
use rasm_drawing_views::{Body, Projection, View, edges, sections};
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, box_solid, quad_surface};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tol(value: f64) -> Result<StrictlyPositiveFinite, Failure> { Ok(StrictlyPositiveFinite::new(value)?) }

fn crease() -> Result<Deflection, Failure> { Ok(Deflection::try_new(0.35)?) }

#[test]
fn near_plane_section_of_unit_cube_produces_exact_unit_cap_and_cut_edges() -> Result<(), Failure> {
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.5, 0.5, 2.0), &Point3::new(0.5, 0.5, 0.0), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 1.5, 10.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(cube)], crease()?, tol(1e-3)?, None)?;
    let caps = sections(&view)?;
    assert_eq!(caps.len(), 1);
    assert_eq!(caps[0].0, 0);
    assert_abs_diff_eq!(caps[0].1.area().abs(), 1.0, epsilon = 1e-2);

    let cut_perimeter: f64 = edges(&view)?.iter().filter(|edge| edge.class == Class { kind: EdgeKind::Cut, visibility: Visibility::Visible }).map(|edge| edge.path.perimeter(1e-4)).sum();
    assert_abs_diff_eq!(cut_perimeter, 4.0, epsilon = 2e-2);
    Ok(())
}

#[test]
fn near_plane_crossing_surface_emits_cut_edge_and_no_section_cap() -> Result<(), Failure> {
    let sheet = quad_surface([[0.0, 0.0, 0.0], [2.0, 0.0, 0.0], [2.0, 0.0, 2.0], [0.0, 0.0, 2.0]])?;
    let eye = Isometry3::look_at_rh(&Point3::new(1.0, 1.0, 3.0), &Point3::new(1.0, 0.0, 1.0), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-3.0, 3.0, -3.0, 3.0, 2.0, 10.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Surface(sheet)], crease()?, tol(1e-3)?, None)?;
    assert_eq!(sections(&view)?.len(), 0);
    let cut_len: f64 = edges(&view)?.iter().filter(|edge| edge.class.kind == EdgeKind::Cut).map(|edge| edge.path.perimeter(1e-4)).sum();
    assert!(cut_len > 1.0, "surface sliced by near plane must emit a Cut edge");
    Ok(())
}

#[test]
fn solid_entirely_beyond_near_plane_yields_no_sections() -> Result<(), Failure> {
    let cube = box_solid([0.0, 0.0, 0.0], [1.0, 1.0, 1.0])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.5, 0.5, 5.0), &Point3::new(0.5, 0.5, 0.5), &Vector3::y());
    let proj = Projection::Parallel { volume: Orthographic3::new(-2.0, 2.0, -2.0, 2.0, 1.0, 10.0), receding: None };
    let view = View::new(eye, proj, vec![Body::Solid(cube)], crease()?, tol(1e-3)?, None)?;
    assert_eq!(sections(&view)?.len(), 0);
    Ok(())
}
