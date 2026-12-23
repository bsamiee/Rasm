use core::assert_matches;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU16;
use meshopt::SimplifyVertex;
use nalgebra::Point3;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_mesh::Solid;
use rasm_mesh::reduction::{Cloud, Reduced, Reduction, Simplifier, reduce, reduce_points, simplify};
use rasm_mesh::refinement::{Refinement, refine};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::errors::Failure;
use crate::fixtures::{cuboid, volume};

// --- [FIXTURES] ------------------------------------------------------------------------

#[track_caller]
fn subdivided_cube() -> Result<Solid, Failure> { refine(&cuboid([0.0; 3], [2.0; 3])?, Refinement::Divisions(BoundedU16::const_new::<4>(), None), None)?.ok_or(Failure::Missing(Location::caller())) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SURFACES]

#[test]
fn simplify_collapses_subdivided_flat_cube_preserving_exact_volume() -> Result<(), Failure> {
    let dense = subdivided_cube()?;
    assert!(dense.triangles().len() > 12, "subdivided cube has more than the minimum 12 triangles");

    let cleaned = simplify(&dense, Some(as_const!(StrictlyPositiveFinite, 1.0e-4)), None)?.ok_or(Location::caller())?;
    assert_eq!(cleaned.triangles().len(), 12, "flat cube simplifies back to 12 triangles");
    assert_abs_diff_eq!(volume(&cleaned), 8.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn absent_reduction_error_bound_allows_nonplanar_edge_collapses() -> Result<(), Failure> {
    let mesh = TriMesh::new(vec![Vector::X, -Vector::X, Vector::Y, -Vector::Y, Vector::Z, -Vector::Z], vec![[0, 2, 4], [2, 1, 4], [1, 3, 4], [3, 0, 4], [2, 0, 5], [1, 2, 5], [3, 1, 5], [0, 3, 5]])?;
    let Reduced { mesh: reduced, error, .. } = reduce(Reduction { triangles: 4, .. }, |_| SimplifyVertex::None, &mesh)?.ok_or(Location::caller())?;
    assert_eq!(reduced.indices().len(), 4);
    assert!(error > 0.0 && error.is_finite(), "reducing a nonplanar octahedron cannot have zero geometric error: {error}");
    Ok(())
}

#[rstest]
#[case::topology(Simplifier::Topology(meshopt::SimplifyOptions::empty()), 0.05)]
#[case::sloppy(Simplifier::Sloppy, 0.5)]
fn reduce_respects_locked_vertex_and_error_bound(#[case] simplifier: Simplifier, #[case] limit: f64) -> Result<(), Failure> {
    let (dense_mesh, _) = subdivided_cube()?.export()?;
    let locked = dense_mesh.vertices().iter().position(|vertex| vertex.x > 0.1 && vertex.x < 1.9 && vertex.y > 0.1 && vertex.y < 1.9).ok_or(Location::caller())?;
    let Reduced { mesh: reduced, source_vertices, error, .. } = reduce(
        Reduction { target_error: Some(StrictlyPositiveFinite::try_from(limit)?), triangles: 24, simplifier },
        |index| match index {
            vertex if vertex == locked => SimplifyVertex::Lock,
            _ => SimplifyVertex::None,
        },
        &dense_mesh,
    )?
    .ok_or(Location::caller())?;
    assert!(reduced.indices().len() < dense_mesh.indices().len(), "requested 24 triangles; got {}", reduced.indices().len());
    assert!(error <= limit + 1.0e-5, "error bound {limit} exceeded: {error}");
    assert!(source_vertices.contains(&locked.strict_cast::<u32>()), "locked vertex {locked} was removed");
    assert!(
        source_vertices.iter().map(|index| dense_mesh.vertices().get(index.strict_cast::<usize>())).eq(reduced.vertices().iter().map(Some)),
        "compact vertices must match their original positions"
    );
    Ok(())
}

// --- [POINT_CLOUDS]

#[rstest]
#[case::empty(&[], 10, &[])]
#[case::zero(&[Point3::new(1.0, 2.0, 3.0)], 0, &[])]
#[case::above_count(&[Point3::new(1.0, 2.0, 3.0), Point3::new(-1.0, 4.0, 9.0)], 100, &[0, 1])]
fn reduce_points_obeys_target_count_boundaries(#[case] points: &[Point3<f64>], #[case] target: usize, #[case] expected: &[u32]) {
    let mut indices = reduce_points(Cloud::Plain(points), target);
    indices.sort_unstable();
    assert_eq!(indices, expected);
}

#[test]
fn weighted_color_changes_representative_of_one_spatial_cell() {
    let points = [(Point3::new(0.0, 0.0, 0.0), [0.0, 1.0, 0.0]), (Point3::new(1.0, 0.0, 0.0), [1.0, 0.0, 0.0]), (Point3::new(2.0, 0.0, 0.0), [0.0, 1.0, 0.0])];
    assert_eq!(reduce_points(Cloud::Plain(&points.map(|(point, _)| point)), 1), vec![1]);
    let selected = reduce_points(Cloud::Colored { points: &points, color_weight: 10.0 }, 1);
    assert_matches!(selected.as_slice(), [0 | 2]);
}
