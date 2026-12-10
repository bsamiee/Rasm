use core::assert_matches;
use core::f64::consts::PI;
use core::num::NonZero;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use fidget::context::Tree;
use fidget::render::CancelToken;
use nalgebra::{Point3, Vector3};
use parry3d_f64::shape::TriMesh;
use rasm_implicit_modeling::{Boundary, Domain, Evaluation, Field, ImplicitError, Shape, mesh};
use rstest::rstest;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn eval_single() -> Evaluation<'static> { Evaluation { batch: const { NonZero::new(64).unwrap() }, threads: None, .. } }

fn signed_volume(surface: &TriMesh) -> f64 {
    let vertices = surface.vertices();
    surface
        .indices()
        .iter()
        .map(|&[first, second, third]| {
            let v0 = vertices[usize::try_from(first).unwrap_or(0)];
            let v1 = vertices[usize::try_from(second).unwrap_or(0)];
            let v2 = vertices[usize::try_from(third).unwrap_or(0)];
            v0.dot(v1.cross(v2)) / 6.0
        })
        .sum()
}

#[rstest]
#[case::open_sphere(Boundary::Open)]
#[case::capped_sphere(Boundary::Capped)]
fn meshed_sphere_matches_analytic_volume_and_outward_gradients(#[case] boundary: Boundary) -> Result<(), Failure> {
    let (x, y, z) = Tree::axes();
    let tree = (x.square() + y.square() + z.square()).sqrt() - 1.0_f32;
    let shape = Shape::from(Field { origin: Point3::origin(), tree });
    let domain = Domain::new(RangeInclusive { start: Point3::new(-1.5, -1.5, -1.5), last: Point3::new(1.5, 1.5, 1.5) }).ok_or(Failure::Missing("domain"))?;
    let surface = mesh(&shape, &eval_single(), 0.2, boundary, domain)?.ok_or(Failure::Missing("sphere mesh"))?;

    let expected_volume = (4.0 / 3.0) * PI;
    let volume = signed_volume(&surface.mesh).abs();
    assert_abs_diff_eq!(volume, expected_volume, epsilon = 0.08);
    assert_eq!(surface.gradients.len(), surface.mesh.vertices().len());

    for (vertex, gradient) in surface.mesh.vertices().iter().zip(&surface.gradients) {
        let pos = Vector3::new(vertex.x, vertex.y, vertex.z);
        assert_abs_diff_eq!(pos.norm(), 1.0, epsilon = 0.03);
        let cosine = pos.normalize().dot(&gradient.normalize());
        assert!(cosine > 0.99, "vertex gradient aligns with outward radial normal: {cosine}");
    }
    Ok(())
}

#[test]
fn capped_half_space_closes_box_with_exact_volume() -> Result<(), Failure> {
    let (_, _, z) = Tree::axes();
    let shape = Shape::from(Field { origin: Point3::origin(), tree: z });
    let domain = Domain::new(RangeInclusive { start: Point3::new(-1.0, -1.0, -1.0), last: Point3::new(1.0, 1.0, 1.0) }).ok_or(Failure::Missing("domain"))?;
    let surface = mesh(&shape, &eval_single(), 0.25, Boundary::Capped, domain)?.ok_or(Failure::Missing("capped half space"))?;
    let volume = signed_volume(&surface.mesh).abs();
    assert_abs_diff_eq!(volume, 4.0, epsilon = 0.05);
    Ok(())
}

#[test]
fn mesh_returns_none_outside_surface_and_refuses_singular_or_cancelled() -> Result<(), Failure> {
    let (x, y, z) = Tree::axes();
    let sphere = Shape::from(Field { origin: Point3::origin(), tree: (x.square() + y.square() + z.square()).sqrt() - 1.0_f32 });
    let empty_domain = Domain::new(RangeInclusive { start: Point3::new(3.0, 3.0, 3.0), last: Point3::new(5.0, 5.0, 5.0) }).ok_or(Failure::Missing("empty domain"))?;
    assert!(mesh(&sphere, &eval_single(), 0.5, Boundary::Open, empty_domain)?.is_none());

    let singular = Shape::from(Field { origin: Point3::origin(), tree: Tree::constant(1.0_f32) / x });
    let straddling = Domain::new(RangeInclusive { start: Point3::new(-1.0, -1.0, -1.0), last: Point3::new(1.0, 1.0, 1.0) }).ok_or(Failure::Missing("straddling"))?;
    assert_matches!(mesh(&singular, &eval_single(), 0.5, Boundary::Open, straddling), Err(ImplicitError::Singular { .. }));

    let token = CancelToken::new();
    token.cancel();
    let cancelled = Evaluation { cancel: Some(token), ..eval_single() };
    assert_matches!(mesh(&sphere, &cancelled, 0.5, Boundary::Open, straddling), Err(ImplicitError::Cancelled));
    Ok(())
}
