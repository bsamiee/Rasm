use core::f64::consts::PI;
use core::num::NonZero;
use core::range::RangeInclusive;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use fidget::context::Tree;
use fidget::render::CancelToken;
use itertools::Itertools as _;
use nalgebra::{Point3, Vector3};
use parry3d_f64::mass_properties::details::trimesh_signed_volume_and_center_of_mass;
use parry3d_f64::shape::TriMesh;
use rasm_implicit_modeling::{Boundary, Domain, Evaluation, Field, ImplicitError, Shape, mesh};
use rstest::rstest;

use crate::{Failure, Missing};

// --- [CONSTANTS] -----------------------------------------------------------------------

const EVALUATION: Evaluation<'static> = Evaluation { batch: NonZero::new(64).unwrap(), threads: None, .. };

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn assert_closed_oriented(surface: &TriMesh) {
    let uses = surface.indices().iter().flat_map(|&[first, second, third]| [(first, second), (second, third), (third, first)]).counts();
    assert!(uses.iter().all(|(&(first, second), &count)| first != second && count == 1 && uses.get(&(second, first)) == Some(&1)), "every directed triangle edge must have exactly one opposite");
}

#[test]
fn meshed_sphere_matches_analytic_volume_and_outward_gradients() -> Result<(), Failure> {
    let (x, y, z) = Tree::axes();
    let center = Point3::new(2.0, -3.0, 1.5);
    let tree = (x.square() + y.square() + z.square()).sqrt() - 1.0_f32;
    let shape = Shape::from(Field { origin: center, tree });
    let domain = Domain::new(RangeInclusive { start: center - Vector3::repeat(1.5), last: center + Vector3::repeat(1.5) }).ok_or(Failure::Missing(Missing::Domain))?;
    let surface = mesh(&shape, &EVALUATION, 0.2, Boundary::Open, domain)?.ok_or(Failure::Missing(Missing::SphereMesh))?;

    let (volume, centroid) = trimesh_signed_volume_and_center_of_mass(surface.mesh.vertices(), surface.mesh.indices());
    assert_abs_diff_eq!(volume, (4.0 / 3.0) * PI, epsilon = 0.08);
    assert_abs_diff_eq!([centroid.x, centroid.y, centroid.z].as_slice(), center.coords.as_slice(), epsilon = 0.01);
    assert_closed_oriented(&surface.mesh);
    assert_eq!(surface.gradients.len(), surface.mesh.vertices().len());
    iter::zip(surface.mesh.vertices(), &surface.gradients).for_each(|(vertex, gradient)| {
        let pos = Vector3::new(vertex.x, vertex.y, vertex.z) - center.coords;
        assert_abs_diff_eq!(pos.norm(), 1.0, epsilon = 0.03);
        assert_abs_diff_eq!(gradient.as_slice(), pos.normalize().as_slice(), epsilon = 1.0e-4);
    });
    Ok(())
}

#[test]
fn capped_half_space_closes_box_with_analytic_volume() -> Result<(), Failure> {
    let shape = Shape::from(Field { origin: Point3::origin(), tree: Tree::z() });
    let domain = Domain::new(RangeInclusive { start: Point3::new(-1.0, -1.0, -1.0), last: Point3::new(1.0, 1.0, 1.0) }).ok_or(Failure::Missing(Missing::Domain))?;
    let surface = mesh(&shape, &EVALUATION, 0.25, Boundary::Capped, domain)?.ok_or(Failure::Missing(Missing::CappedHalfSpace))?;
    let (volume, center) = trimesh_signed_volume_and_center_of_mass(surface.mesh.vertices(), surface.mesh.indices());
    assert_abs_diff_eq!(volume, 4.0, epsilon = 0.05);
    assert_abs_diff_eq!([center.x, center.y, center.z].as_slice(), [0.0, 0.0, -0.5].as_slice(), epsilon = 0.02);
    assert_closed_oriented(&surface.mesh);
    Ok(())
}

#[test]
fn open_half_space_has_uncapped_boundary_and_constant_gradient() -> Result<(), Failure> {
    let shape = Shape::from(Field { origin: Point3::origin(), tree: Tree::z() - 0.3 });
    let domain = Domain::new(RangeInclusive { start: Point3::new(-2.0, -1.0, -1.0), last: Point3::new(2.0, 1.0, 1.0) }).ok_or(Failure::Missing(Missing::Domain))?;
    let surface = mesh(&shape, &EVALUATION, 0.25, Boundary::Open, domain)?.ok_or(Failure::Missing(Missing::OpenHalfSpace))?;
    assert_eq!(surface.gradients.len(), surface.mesh.vertices().len());
    iter::zip(surface.mesh.vertices(), &surface.gradients).for_each(|(vertex, &gradient)| {
        assert_abs_diff_eq!(vertex.z, 0.3, epsilon = 1.0e-5);
        assert_eq!(gradient, Vector3::z());
        assert!(vertex.x.abs() <= 2.0 && vertex.y.abs() <= 1.0, "vertex outside open domain: {vertex}");
    });
    let edges = surface.mesh.indices().iter().flat_map(|&[first, second, third]| [[first, second], [second, third], [third, first]].map(|[left, right]| [left.min(right), left.max(right)])).counts();
    assert!(edges.values().any(|&count| count == 1), "open half-space must retain a boundary");
    Ok(())
}

#[rstest]
#[case::entirely_inside(-1.0)]
#[case::entirely_outside(1.0)]
fn open_mesh_returns_no_surface_for_constant_sign_field(#[case] value: f32) -> Result<(), Failure> {
    let shape = Shape::from(Field { origin: Point3::origin(), tree: Tree::constant(value) });
    let domain = Domain::new(RangeInclusive { start: Point3::new(-1.0, -1.0, -1.0), last: Point3::new(1.0, 1.0, 1.0) }).ok_or(Failure::Missing(Missing::Domain))?;
    assert_matches!(mesh(&shape, &EVALUATION, 0.5, Boundary::Open, domain), Ok(None));
    Ok(())
}

#[rstest]
#[case::uncapped(Boundary::Open)]
#[case::capped(Boundary::Capped)]
fn mesh_refuses_singular_field_even_when_clipped(#[case] boundary: Boundary) -> Result<(), Failure> {
    let singular = Shape::from(Field { origin: Point3::origin(), tree: Tree::constant(1.0_f32) / Tree::x() });
    let domain = Domain::new(RangeInclusive { start: Point3::new(-1.0, -1.0, -1.0), last: Point3::new(1.0, 1.0, 1.0) }).ok_or(Failure::Missing(Missing::Domain))?;
    assert_matches!(mesh(&singular, &EVALUATION, 0.5, boundary, domain), Err(ImplicitError::Singular { cell }) if cell.start.x <= 0.0 && cell.last.x >= 0.0);
    Ok(())
}

#[test]
fn capped_mesh_does_not_mask_nan_field() -> Result<(), Failure> {
    let shape = Shape::from(Field { origin: Point3::origin(), tree: Tree::x().sqrt() });
    let domain = Domain::new(RangeInclusive { start: Point3::new(-1.0, -1.0, -1.0), last: Point3::new(1.0, 1.0, 1.0) }).ok_or(Failure::Missing(Missing::Domain))?;
    assert_matches!(mesh(&shape, &EVALUATION, 0.5, Boundary::Capped, domain), Err(ImplicitError::Singular { cell }) if cell.start.x < 0.0);
    Ok(())
}

#[test]
fn cancelled_meshing_returns_cancelled() -> Result<(), Failure> {
    let shape = Shape::from(Field { origin: Point3::origin(), tree: Tree::z() });
    let domain = Domain::new(RangeInclusive { start: Point3::new(-1.0, -1.0, -1.0), last: Point3::new(1.0, 1.0, 1.0) }).ok_or(Failure::Missing(Missing::Domain))?;
    let token = CancelToken::new();
    token.cancel();
    let cancelled = Evaluation { cancel: Some(token), ..EVALUATION };
    assert_matches!(mesh(&shape, &cancelled, 0.5, Boundary::Open, domain), Err(ImplicitError::Cancelled));
    Ok(())
}
