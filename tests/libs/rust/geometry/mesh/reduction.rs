use core::assert_matches;

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU16;
use itertools::Itertools as _;
use meshopt::SimplifyVertex;
use nalgebra::Point3;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_mesh::{Cloud, MeshError, Operation, Reduced, Reduction, Refinement, Simplifier, export, measure, reduce, reduce_points, refine, simplify};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::fixtures::{Failure, Missing, make_box};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn simplify_collapses_subdivided_flat_cube_preserving_exact_volume() -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0)?;
    let dense = refine(&cube, Refinement::Divisions(BoundedU16::const_new::<4>(), None), None)?.ok_or(Failure::Missing(Missing::Refined))?;
    let (dense_mesh, _) = export(&dense)?;
    assert!(dense_mesh.indices().len() > 12, "subdivided cube has more than the minimum 12 triangles");

    let cleaned = simplify(&dense, Some(as_const!(StrictlyPositiveFinite, 1.0e-4)), None)?.ok_or(Failure::Missing(Missing::Simplified))?;
    let (clean_mesh, _) = export(&cleaned)?;
    assert_eq!(clean_mesh.indices().len(), 12, "flat cube simplifies back to 12 triangles");
    assert_abs_diff_eq!(measure(&cleaned).mass_properties.mass(), 8.0, epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::topology(Simplifier::Topology(meshopt::SimplifyOptions::empty()), 0.05)]
#[case::sloppy(Simplifier::Sloppy, 0.5)]
fn reduce_respects_locked_vertex_and_error_bound(#[case] simplifier: Simplifier, #[case] limit: f64) -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0)?;
    let dense = refine(&cube, Refinement::Divisions(BoundedU16::const_new::<4>(), None), None)?.ok_or(Failure::Missing(Missing::Refined))?;
    let (dense_mesh, _) = export(&dense)?;
    let (locked, &position) =
        dense_mesh.vertices().iter().enumerate().find(|(_, vertex)| vertex.x > 0.1 && vertex.x < 1.9 && vertex.y > 0.1 && vertex.y < 1.9).ok_or(Failure::Missing(Missing::InteriorFaceVertex))?;
    let Reduced { mesh: reduced, error, .. } = reduce(
        Reduction { target_error: Some(StrictlyPositiveFinite::try_from(limit)?), triangles: 24, simplifier },
        |index| match index {
            vertex if vertex == locked => SimplifyVertex::Lock,
            _ => SimplifyVertex::None,
        },
        &dense_mesh,
    )?
    .ok_or(Failure::Missing(Missing::Reduced))?;
    assert!(reduced.indices().len() < dense_mesh.indices().len(), "requested 24 triangles; got {}", reduced.indices().len());
    assert!(error <= limit + 1.0e-5, "error bound {limit} exceeded: {error}");
    assert!(reduced.vertices().contains(&position), "locked interior point {position} moved or was removed");
    Ok(())
}

#[test]
fn absent_reduction_error_bound_allows_nonplanar_edge_collapses() -> Result<(), Failure> {
    let mesh = TriMesh::new(vec![Vector::X, -Vector::X, Vector::Y, -Vector::Y, Vector::Z, -Vector::Z], vec![[0, 2, 4], [2, 1, 4], [1, 3, 4], [3, 0, 4], [2, 0, 5], [1, 2, 5], [3, 1, 5], [0, 3, 5]])
        .map_err(|source| MeshError::Mesh { operation: Operation::Reduce, source })?;
    let Reduced { mesh: reduced, error, .. } = reduce(Reduction { triangles: 4, .. }, |_| SimplifyVertex::None, &mesh)?.ok_or(Failure::Missing(Missing::ReducedOctahedron))?;
    assert_eq!(reduced.indices().len(), 4);
    assert!(error > 0.0 && error.is_finite(), "reducing a nonplanar octahedron cannot have zero geometric error: {error}");
    Ok(())
}

#[rstest]
#[case::empty(&[], 10, vec![])]
#[case::zero(&[Point3::new(1.0, 2.0, 3.0)], 0, vec![])]
#[case::above_count(&[Point3::new(1.0, 2.0, 3.0), Point3::new(-1.0, 4.0, 9.0)], 100, vec![0, 1])]
fn reduce_points_obeys_target_count_boundaries(#[case] points: &[Point3<f64>], #[case] target: usize, #[case] expected: Vec<u32>) {
    assert_eq!(reduce_points(Cloud::Plain(points), target).into_iter().sorted().collect_vec(), expected);
}

#[test]
fn weighted_color_changes_representative_of_one_spatial_cell() {
    let points = [(Point3::new(0.0, 0.0, 0.0), [0.0, 1.0, 0.0]), (Point3::new(1.0, 0.0, 0.0), [1.0, 0.0, 0.0]), (Point3::new(2.0, 0.0, 0.0), [0.0, 1.0, 0.0])];
    assert_eq!(reduce_points(Cloud::Plain(&points.map(|(point, _)| point)), 1), vec![1]);
    let selected = reduce_points(Cloud::Colored { points: &points, color_weight: 10.0 }, 1);
    assert_matches!(&selected, [0 | 2]);
}
