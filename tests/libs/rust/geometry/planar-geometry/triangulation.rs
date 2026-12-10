use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use nalgebra::Point2;
use rasm_planar_geometry::{PlanarError, Region, Triangulation};
use spade::RefinementParameters;

use crate::fixtures::{Failure, circle, rect, tol};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn signed_triangle_area(first: Point2<f64>, second: Point2<f64>, third: Point2<f64>) -> f64 {
    let ab = second - first;
    let ac = third - first;
    0.5 * ab.x.mul_add(ac.y, -(ab.y * ac.x))
}

#[test]
fn triangulation_of_island_in_hole_conserves_area_is_ccw_and_maps_sites() -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let outer = rect(-10.0, -10.0, 10.0, 10.0, eps)?;
    let moat = rect(-6.0, -6.0, 6.0, 6.0, eps)?;
    let island = rect(-2.0, -2.0, 2.0, 2.0, eps)?;
    let region = Region::new([(outer, vec![moat]), (island, vec![])], eps)?;

    let sites = [Point2::new(8.0, 0.0), Point2::new(4.0, 0.0), Point2::new(0.0, 0.0), Point2::new(20.0, 20.0)];
    let params = RefinementParameters::new().with_max_allowed_area(16.0);
    let mesh = Triangulation::new(&region, sites, tol(1.0e-3)?, Some(params))?;
    let vertices: &[Point2<f64>] = mesh.as_ref();
    let triangles: &[[usize; 3]] = mesh.as_ref();
    let mapped: &[Option<usize>] = mesh.as_ref();
    let complete: &bool = mesh.as_ref();

    assert!(*complete);
    let area_sum = triangles
        .iter()
        .map(|triangle| {
            let [first, second, third] = triangle.map(|index| vertices[index]);
            let area = signed_triangle_area(first, second, third);
            let centroid = (first.coords + second.coords + third.coords) / 3.0;
            let radius = centroid.x.abs().max(centroid.y.abs());
            assert!(area > 0.0 && area <= 16.0 + 1.0e-8, "CCW refined triangle {triangle:?} has area {area}");
            assert!(radius <= 2.0 || (6.0..=10.0).contains(&radius), "triangle centroid {centroid:?} is outside the solid");
            area
        })
        .sum::<f64>();
    assert_abs_diff_eq!(area_sum, 272.0, epsilon = 1.0e-8);

    assert!(mapped[0].is_some_and(|slot| (vertices[slot] - sites[0]).norm() < 1.0e-9));
    assert_eq!(mapped[1], None, "site in moat hole is excluded");
    assert!(mapped[2].is_some_and(|slot| (vertices[slot] - sites[2]).norm() < 1.0e-9));
    assert_eq!(mapped[3], None, "site outside region is excluded");
    Ok(())
}

#[test]
fn triangulation_refuses_non_finite_sites_and_crossing_flattened_constraints() -> Result<(), Failure> {
    let eps = tol(1.0e-7)?;
    let square = Region::from(rect(0.0, 0.0, 4.0, 4.0, eps)?);
    let bad_site = Triangulation::new(&square, [Point2::new(f64::NAN, 1.0)], tol(1.0e-3)?, None);
    assert_matches!(bad_site, Err(PlanarError::Insertion { sites }) if sites.first().0 == 0);

    let outer = circle(Point2::origin(), 1.01, eps)?;
    let inner = rasm_planar_geometry::Polyline::<{ rasm_planar_geometry::Closure::Closed }>::new([(Point2::new(0.0, -1.0), 1.0), (Point2::new(0.0, 1.0), 1.0)], eps)?;
    let thin_ring = Region::new([(outer, vec![inner])], eps)?;
    let coarse = Triangulation::new(&thin_ring, iter::empty::<Point2<f64>>(), tol(0.25)?, None);
    assert_matches!(coarse, Err(PlanarError::Crossing { .. }));
    Ok(())
}
