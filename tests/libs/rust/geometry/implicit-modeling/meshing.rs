use core::assert_matches;
use core::f64::consts::PI;
use core::num::NonZero;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use fidget::context::Tree;
use itertools::{Itertools as _, zip_eq};
use nalgebra::{Point3, Vector3};
use parry3d_f64::mass_properties::details::trimesh_signed_volume_and_center_of_mass;
use parry3d_f64::shape::TriMesh;
use rasm_implicit_modeling::meshing::{Boundary, Surface, mesh};
use rasm_implicit_modeling::{Evaluation, Field, ImplicitError, Shape};
use rstest::rstest;

use crate::errors::Failure;
use crate::{at_origin, cancelled, centered_domain, sphere_tree};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn assert_closed_oriented(surface: &TriMesh) {
    let uses = directed_edges(surface).counts();
    assert!(uses.iter().all(|(&[first, second], &count)| first != second && count == 1 && uses.get(&[second, first]) == Some(&1)), "every directed triangle edge must have exactly one opposite");
}

fn directed_edges(surface: &TriMesh) -> impl Iterator<Item = [u32; 2]> { surface.indices().iter().flat_map(|&[first, middle, last]| [[first, middle], [middle, last], [last, first]]) }

// --- [FIXTURES] ------------------------------------------------------------------------

const EVALUATION: Evaluation<'static> = Evaluation { batch: NonZero::new(64).unwrap(), threads: None, .. };

#[track_caller]
fn mesh_in_cube(tree: Tree, evaluation: &Evaluation<'_>, size: f64, boundary: Boundary) -> Result<Option<Surface>, Failure> {
    mesh(&at_origin(tree), evaluation, size, boundary, centered_domain(Point3::origin(), Vector3::repeat(1.0))?).map_err(Failure::from)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SURFACES]

#[test]
fn capped_half_space_closes_box_with_analytic_volume() -> Result<(), Failure> {
    let surface = mesh_in_cube(Tree::z(), &EVALUATION, 0.25, Boundary::Capped)?.ok_or(Location::caller())?;
    let (volume, center) = trimesh_signed_volume_and_center_of_mass(surface.mesh.vertices(), surface.mesh.indices());
    assert_abs_diff_eq!(volume, 4.0, epsilon = 0.05);
    assert_abs_diff_eq!(center.as_ref().as_slice(), [0.0, 0.0, -0.5].as_slice(), epsilon = 0.02);
    assert_closed_oriented(&surface.mesh);
    Ok(())
}

#[test]
fn meshed_sphere_matches_analytic_volume_and_outward_gradients() -> Result<(), Failure> {
    let center = Point3::new(2.0, -3.0, 1.5);
    let shape = Shape::from(Field { origin: center, tree: sphere_tree(1.0) });
    let domain = centered_domain(center, Vector3::repeat(1.5))?;
    let surface = mesh(&shape, &EVALUATION, 0.2, Boundary::Open, domain)?.ok_or(Location::caller())?;

    let (volume, centroid) = trimesh_signed_volume_and_center_of_mass(surface.mesh.vertices(), surface.mesh.indices());
    assert_abs_diff_eq!(volume, (4.0 / 3.0) * PI, epsilon = 0.08);
    assert_abs_diff_eq!(centroid.as_ref().as_slice(), center.coords.as_slice(), epsilon = 0.01);
    assert_closed_oriented(&surface.mesh);
    zip_eq(surface.mesh.vertices(), &surface.gradients).for_each(|(&vertex, gradient)| {
        let pos = Vector3::from(vertex) - center.coords;
        assert_abs_diff_eq!(pos.norm(), 1.0, epsilon = 0.03);
        assert_abs_diff_eq!(gradient.as_slice(), pos.normalize().as_slice(), epsilon = 1.0e-4);
    });
    Ok(())
}

#[test]
fn open_half_space_has_uncapped_boundary_and_constant_gradient() -> Result<(), Failure> {
    let shape = at_origin(Tree::z() - 0.3);
    let domain = centered_domain(Point3::origin(), Vector3::new(2.0, 1.0, 1.0))?;
    let surface = mesh(&shape, &EVALUATION, 0.25, Boundary::Open, domain)?.ok_or(Location::caller())?;
    zip_eq(surface.mesh.vertices(), &surface.gradients).for_each(|(vertex, &gradient)| {
        assert_abs_diff_eq!(vertex.z, 0.3, epsilon = 1.0e-5);
        assert_eq!(gradient, Vector3::z());
        assert!(vertex.x.abs() <= 2.0 && vertex.y.abs() <= 1.0, "vertex outside open domain: {vertex}");
    });
    let edges = directed_edges(&surface.mesh).counts_by(|[left, right]| [left.min(right), left.max(right)]);
    assert!(edges.values().any(|&count| count == 1), "open half-space must retain a boundary");
    Ok(())
}

#[rstest]
#[case::entirely_inside(-1.0)]
#[case::entirely_outside(1.0)]
fn open_mesh_returns_no_surface_for_constant_sign_field(#[case] value: f32) -> Result<(), Failure> {
    assert_matches!(mesh_in_cube(Tree::constant(value), &EVALUATION, 0.5, Boundary::Open)?, None);
    Ok(())
}

// --- [FAILURES]

#[test]
fn cancelled_meshing_returns_cancelled() {
    let result = mesh_in_cube(Tree::z(), &cancelled(EVALUATION), 0.5, Boundary::Open);
    assert_matches!(result, Err(Failure::Implicit(ImplicitError::Cancelled)));
}

#[test]
fn capped_mesh_does_not_mask_nan_field() {
    let result = mesh_in_cube(Tree::x().sqrt(), &EVALUATION, 0.5, Boundary::Capped);
    assert_matches!(result, Err(Failure::Implicit(ImplicitError::Singular { cell })) if cell.start.x < 0.0);
}

#[rstest]
#[case::uncapped(Boundary::Open)]
#[case::capped(Boundary::Capped)]
fn mesh_refuses_singular_field_even_when_clipped(#[case] boundary: Boundary) {
    let result = mesh_in_cube(Tree::constant(1.0_f32) / Tree::x(), &EVALUATION, 0.5, boundary);
    assert_matches!(result, Err(Failure::Implicit(ImplicitError::Singular { cell })) if cell.start.x <= 0.0 && cell.last.x >= 0.0);
}
