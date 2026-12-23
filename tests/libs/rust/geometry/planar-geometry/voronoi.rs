use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use geo::{Area, BooleanOps as _, Contains as _, CoordsIter as _};
use geo_types::{MultiPolygon, Polygon};
use itertools::Itertools as _;
use nalgebra::{Point2, distance_squared};
use proptest::collection::vec;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_planar_geometry::tessellation::Voronoi;
use rasm_planar_geometry::{PlanarError, Region};
use rstest::rstest;
use typed_floats::as_const;

use crate::fixtures::{EPSILON, linear, rect};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn voronoi_refuses_non_finite_site_and_handles_duplicate_sites() -> Result<(), PlanarError> {
    assert_matches!(Voronoi::new([Point2::new(1.0, 1.0), Point2::new(f64::NAN, 2.0)]), Err(PlanarError::Insertion { sites }) if sites.first().0 == 1);

    let boundary = Region::from(rect(0.0, 0.0, 10.0, 10.0)?);
    let diagram = Voronoi::new([Point2::new(2.0, 5.0), Point2::new(2.0, 5.0), Point2::new(8.0, 5.0)])?;
    let cells = diagram.clip(&boundary, EPSILON)?;
    assert_eq!(cells.len(), 3);
    assert_abs_diff_eq!([cells[0].area(), cells[2].area()], [50.0; 2], epsilon = 1.0e-5);
    assert!(cells[1].is_empty(), "duplicate site gets empty cell");
    assert!(cells[1].area().abs() < 1.0e-9, "duplicate cell has zero area");
    Ok(())
}

#[rstest]
#[case::no_sites(&[], &[])]
#[case::one_site_inside(&[Point2::new(2.0, 2.0)], &[96.0])]
#[case::one_site_outside(&[Point2::new(-100.0, 50.0)], &[96.0])]
fn voronoi_without_competing_sites_keeps_the_entire_clipping_region(#[case] sites: &[Point2<f64>], #[case] areas: &[f64]) -> Result<(), PlanarError> {
    let domain = Region::new([(rect(0.0, 0.0, 10.0, 10.0)?, [rect(3.0, 4.0, 5.0, 6.0)?])], EPSILON)?;
    let cells = Voronoi::new(sites)?.clip(&domain, EPSILON)?;
    let obtained = cells.iter().map(|cell| cell.to_multi_polygon(EPSILON).map(|polygon| polygon.unsigned_area())).collect::<Result<Vec<_>, _>>()?;
    assert_abs_diff_eq!(obtained.as_slice(), areas, epsilon = 1.0e-6);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn voronoi_partitions_non_convex_holed_region_with_nearest_site_property(
    #[strategy = vec((0_u8..20, 0_u8..20).prop_map(|(x, y)| Point2::new(f64::from(x) / 2.0, f64::from(y) / 2.0)), 3..=7)] sites: Vec<Point2<f64>>,
) {
    let eps = as_const!(StrictlyPositiveFinite, 1.0e-6);
    let exterior = [(0.0, 0.0), (10.0, 0.0), (10.0, 5.0), (5.0, 5.0), (5.0, 10.0), (0.0, 10.0)];
    let hole = [(1.0, 1.0), (3.0, 1.0), (3.0, 3.0), (1.0, 3.0)];
    let boundary = Region::new([(linear(exterior, eps)?, [linear(hole, eps)?])], eps)?;
    let cells = Voronoi::new(&sites)?.clip(&boundary, eps)?;
    prop_assert_eq!(cells.len(), sites.len());

    let polygons = cells.iter().map(|cell| cell.to_multi_polygon(eps)).collect::<Result<Vec<_>, _>>()?;
    let domain = MultiPolygon::from(Polygon::new(exterior.into_iter().collect(), vec![hole.into_iter().collect()]));
    let total_cell_area: f64 = polygons.iter().map(Area::unsigned_area).sum();
    prop_assert!((total_cell_area - 71.0).abs() < 1.0e-4, "partition area {total_cell_area} for {sites:?}");
    polygons.iter().enumerate().array_combinations().try_for_each(|[(left, first), (right, second)]| {
        prop_assert!(first.intersection(second).unsigned_area() < 1.0e-5, "cells {left} and {right} overlap");
        Ok::<(), TestCaseError>(())
    })?;

    iter::zip(&sites, &polygons).enumerate().try_for_each(|(index, (site, cell))| {
        prop_assert!(cell.difference(&domain).unsigned_area() < 1.0e-5, "cell {index} escapes clipping domain");
        prop_assert!(!sites[..index].contains(site) || cell.0.is_empty(), "duplicate site {index} keeps a non-empty cell");
        cell.exterior_coords_iter().try_for_each(|coord| {
            let point = Point2::new(coord.x, coord.y);
            let squared = |candidate| distance_squared(&point, candidate);
            let own_dist = squared(site).sqrt();
            let min_dist = sites.iter().map(squared).fold(f64::INFINITY, f64::min).sqrt();
            prop_assert!(own_dist <= min_dist + 1.0e-4, "Voronoi vertex {point:?} closer to another site: {own_dist} > {min_dist}");
            Ok::<(), TestCaseError>(())
        })
    })?;
    (0..10).cartesian_product(0..10).map(|(x, y)| geo_types::Point::new(f64::from(x) + 0.31, f64::from(y) + 0.27)).filter(|probe| domain.contains(probe)).try_for_each(|probe| {
        let point = Point2::new(probe.x(), probe.y());
        let mut distances = sites.iter().map(|site| distance_squared(&point, site)).enumerate();
        let (winner, nearest) = distances.clone().min_by(|(_, left), (_, right)| left.total_cmp(right)).ok_or_else(|| TestCaseError::fail(format!("no site for {probe:?}")))?;
        prop_assert!(polygons[winner].contains(&probe) || distances.any(|(index, distance)| index != winner && (distance - nearest).abs() < 1.0e-9), "nearest site {winner} loses {probe:?}");
        Ok::<(), TestCaseError>(())
    })?;
}
