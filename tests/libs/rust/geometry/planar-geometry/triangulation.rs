use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use nalgebra::{Point2, distance};
use rasm_planar_geometry::paths::{Closure, Polyline};
use rasm_planar_geometry::tessellation::Triangulation;
use rasm_planar_geometry::{PlanarError, Region};
use spade::RefinementParameters;
use typed_floats::as_const;

use crate::fixtures::{EPSILON, circle, island_in_moat, rect};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn triangulation_of_island_in_hole_conserves_area_is_ccw_and_maps_sites() -> Result<(), PlanarError> {
    let region = island_in_moat()?;
    let sites = [Point2::new(8.0, 0.0), Point2::new(4.0, 0.0), Point2::origin(), Point2::new(20.0, 20.0)];
    let max_area = 16.0;
    let params = RefinementParameters::new().with_max_allowed_area(max_area);
    let mesh = Triangulation::new(&region, sites, as_const!(StrictlyPositiveFinite, 1.0e-3), Some(params))?;
    assert!(mesh.refinement_complete);
    let area_sum = mesh
        .triangles
        .iter()
        .map(|triangle| {
            let [first, second, third] = triangle.map(|index| mesh.vertices[index]);
            let area = 0.5 * (second - first).perp(&(third - first));
            let centroid = (first.coords + second.coords + third.coords) / 3.0;
            let radius = centroid.amax();
            assert!(area > 0.0 && area <= max_area + 1.0e-8, "CCW refined triangle {triangle:?} has area {area}");
            assert!(radius <= 2.0 || (6.0..=10.0).contains(&radius), "triangle centroid {centroid:?} is outside the solid");
            area
        })
        .sum::<f64>();
    assert_abs_diff_eq!(area_sum, 272.0, epsilon = 1.0e-8);

    assert_matches!(mesh.sites.as_ref(), [Some(outer), None, Some(island), None]
        if distance(&mesh.vertices[*outer], &sites[0]) < 1.0e-9 && distance(&mesh.vertices[*island], &sites[2]) < 1.0e-9,
        "site mapping retains the exterior and island sites and excludes the moat and outside sites");
    Ok(())
}

#[test]
fn triangulation_refuses_non_finite_sites_and_crossing_flattened_constraints() -> Result<(), PlanarError> {
    let square = Region::from(rect(0.0, 0.0, 4.0, 4.0)?);
    let bad_site = Triangulation::new(&square, [Point2::new(f64::NAN, 1.0)], as_const!(StrictlyPositiveFinite, 1.0e-3), None);
    assert_matches!(bad_site, Err(PlanarError::Insertion { sites }) if sites.first().0 == 0);

    let outer = circle(Point2::origin(), 1.01)?;
    let inner = Polyline::<{ Closure::Closed }>::new([(Point2::new(0.0, -1.0), 1.0), (Point2::new(0.0, 1.0), 1.0)], EPSILON)?;
    let thin_ring = Region::new([(outer, [inner])], EPSILON)?;
    let coarse = Triangulation::new(&thin_ring, iter::empty::<Point2<f64>>(), as_const!(StrictlyPositiveFinite, 0.25), None);
    assert_matches!(coarse, Err(PlanarError::Crossing { .. }));
    Ok(())
}
