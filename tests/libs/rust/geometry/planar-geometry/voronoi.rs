use core::assert_matches;

use nalgebra::Point2;
use proptest::collection::vec;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, property_test};
use rasm_planar_geometry::{Closure, PlanarError, Polyline, Region, voronoi};

use crate::{Failure, rect, region_area, tol};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn voronoi_refuses_non_finite_site_and_handles_duplicate_sites() -> Result<(), Failure> {
    let eps = tol(1e-7)?;
    let boundary = Region::from(rect(0.0, 0.0, 10.0, 10.0, eps)?);
    let bad = voronoi([Point2::new(1.0, 1.0), Point2::new(f64::NAN, 2.0)], &boundary, eps);
    assert_matches!(bad, Err(PlanarError::Insertion { sites }) if sites.first().0 == 1);

    let cells = voronoi([Point2::new(2.0, 5.0), Point2::new(2.0, 5.0), Point2::new(8.0, 5.0)], &boundary, eps)?;
    assert_eq!(cells.len(), 3);
    assert!((region_area(&cells[0]) - 50.0).abs() < 1e-5);
    assert!((region_area(&cells[1]) - 0.0).abs() < 1e-9, "duplicate site gets empty cell");
    assert!((region_area(&cells[2]) - 50.0).abs() < 1e-5);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn voronoi_partitions_non_convex_holed_region_with_nearest_site_property(
    #[strategy = vec((0.5_f64..9.5, 0.5_f64..9.5), 3..=7)] coords: Vec<(f64, f64)>,
) -> Result<(), TestCaseError> {
    let eps = tol(1e-6).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let l_shape = Polyline::<{ Closure::Closed }>::new(
        [
            (Point2::new(0.0, 0.0), 0.0),
            (Point2::new(10.0, 0.0), 0.0),
            (Point2::new(10.0, 5.0), 0.0),
            (Point2::new(5.0, 5.0), 0.0),
            (Point2::new(5.0, 10.0), 0.0),
            (Point2::new(0.0, 10.0), 0.0),
        ],
        eps,
    )
    .map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let hole = rect(1.0, 1.0, 3.0, 3.0, eps).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let boundary = Region::new([(l_shape, vec![hole])], eps).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let sites: Vec<Point2<f64>> = coords.into_iter().map(|(px, py)| Point2::new(px, py)).collect();

    let cells = voronoi(&sites, &boundary, eps).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    prop_assert_eq!(cells.len(), sites.len());

    let total_cell_area: f64 = cells.iter().map(region_area).sum();
    let expected_area = region_area(&boundary);
    prop_assert!((total_cell_area - expected_area).abs() < 1e-4, "partition of unity: {total_cell_area} vs {expected_area}");

    let flat_tol = tol(1e-2).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    for (site_idx, cell) in cells.iter().enumerate() {
        for (exterior, _) in cell.polygons() {
            let pts = exterior.points(flat_tol).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
            for point in pts {
                let own_dist = (point - sites[site_idx]).norm();
                let min_dist = sites.iter().map(|other| (point - other).norm()).fold(f64::INFINITY, f64::min);
                prop_assert!(own_dist <= min_dist + 1e-4, "Voronoi vertex closer to another site: {own_dist} > {min_dist}");
            }
        }
    }
    Ok(())
}
