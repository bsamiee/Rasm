use core::assert_matches;

use approx::assert_abs_diff_eq;
use geo::{Area, BooleanOps as _, Contains as _};
use geo_types::{MultiPolygon, Polygon};
use itertools::Itertools as _;
use nalgebra::Point2;
use proptest::collection::vec;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_planar_geometry::{Closure, PlanarError, Polyline, Region, voronoi};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::fixtures::{EPSILON, Failure, Missing, rect, region_area};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn voronoi_refuses_non_finite_site_and_handles_duplicate_sites() -> Result<(), Failure> {
    let boundary = Region::from(rect(0.0, 0.0, 10.0, 10.0, EPSILON)?);
    let bad = voronoi([Point2::new(1.0, 1.0), Point2::new(f64::NAN, 2.0)], &boundary, EPSILON);
    assert_matches!(bad, Err(PlanarError::Insertion { sites }) if sites.first().0 == 1);

    let cells = voronoi([Point2::new(2.0, 5.0), Point2::new(2.0, 5.0), Point2::new(8.0, 5.0)], &boundary, EPSILON)?;
    assert_eq!(cells.len(), 3);
    assert!((region_area(&cells[0]) - 50.0).abs() < 1.0e-5);
    assert!((region_area(&cells[1]) - 0.0).abs() < 1.0e-9, "duplicate site gets empty cell");
    assert!((region_area(&cells[2]) - 50.0).abs() < 1.0e-5);
    Ok(())
}

#[rstest]
#[case::no_sites(vec![], vec![])]
#[case::one_site_inside(vec![Point2::new(2.0, 2.0)], vec![96.0])]
#[case::one_site_outside(vec![Point2::new(-100.0, 50.0)], vec![96.0])]
fn voronoi_without_competing_sites_keeps_the_entire_clipping_region(#[case] sites: Vec<Point2<f64>>, #[case] areas: Vec<f64>) -> Result<(), Failure> {
    let domain = Region::new([(rect(0.0, 0.0, 10.0, 10.0, EPSILON)?, [rect(3.0, 4.0, 5.0, 6.0, EPSILON)?])], EPSILON)?;
    let cells = voronoi(sites, &domain, EPSILON)?;
    let obtained = cells.iter().map(|cell| cell.to_multi_polygon(EPSILON).map(|polygon| polygon.unsigned_area())).collect::<Result<Vec<_>, _>>()?;
    assert_abs_diff_eq!(obtained.as_slice(), areas.as_slice(), epsilon = 1.0e-6);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn voronoi_partitions_non_convex_holed_region_with_nearest_site_property(#[strategy = vec((0_u8..20, 0_u8..20), 3..=7)] coords: Vec<(u8, u8)>) {
    let eps = as_const!(StrictlyPositiveFinite, 1.0e-6);
    let l_shape = Polyline::<{ Closure::Closed }>::new(
        [(Point2::new(0.0, 0.0), 0.0), (Point2::new(10.0, 0.0), 0.0), (Point2::new(10.0, 5.0), 0.0), (Point2::new(5.0, 5.0), 0.0), (Point2::new(5.0, 10.0), 0.0), (Point2::new(0.0, 10.0), 0.0)],
        eps,
    )?;
    let hole = rect(1.0, 1.0, 3.0, 3.0, eps)?;
    let boundary = Region::new([(l_shape, vec![hole])], eps)?;
    let sites: Vec<Point2<f64>> = coords.into_iter().map(|(px, py)| Point2::new(f64::from(px) / 2.0, f64::from(py) / 2.0)).collect();

    let cells = voronoi(&sites, &boundary, eps)?;
    prop_assert_eq!(cells.len(), sites.len());

    let polygons = cells.iter().map(|cell| cell.to_multi_polygon(eps)).collect::<Result<Vec<_>, _>>()?;
    let domain = MultiPolygon(vec![Polygon::new(
        vec![(0.0, 0.0), (10.0, 0.0), (10.0, 5.0), (5.0, 5.0), (5.0, 10.0), (0.0, 10.0), (0.0, 0.0)].into(),
        vec![vec![(1.0, 1.0), (3.0, 1.0), (3.0, 3.0), (1.0, 3.0), (1.0, 1.0)].into()],
    )]);
    let total_cell_area: f64 = polygons.iter().map(Area::unsigned_area).sum();
    prop_assert!((total_cell_area - 71.0).abs() < 1.0e-4, "partition area {total_cell_area} for {sites:?}");
    polygons.iter().enumerate().try_for_each(|(site_idx, cell)| {
        prop_assert!(cell.difference(&domain).unsigned_area() < 1.0e-5, "cell {site_idx} escapes clipping domain");
        prop_assert!(!sites[..site_idx].contains(&sites[site_idx]) || cell == &MultiPolygon(vec![]), "duplicate site {site_idx} keeps a non-empty cell");
        polygons[site_idx + 1..].iter().try_for_each(|other| {
            prop_assert!(cell.intersection(other).unsigned_area() < 1.0e-5, "cells overlap at {site_idx}");
            Ok::<(), TestCaseError>(())
        })?;
        cell.0.iter().flat_map(|polygon| polygon.exterior().coords()).try_for_each(|coord| {
            let point = Point2::new(coord.x, coord.y);
            let own_dist = (point - sites[site_idx]).norm();
            let min_dist = sites.iter().map(|other| (point - other).norm()).fold(f64::INFINITY, f64::min);
            prop_assert!(own_dist <= min_dist + 1.0e-4, "Voronoi vertex {point:?} closer to another site: {own_dist} > {min_dist}");
            Ok::<(), TestCaseError>(())
        })
    })?;
    (0..10).cartesian_product(0..10).map(|(x, y)| geo_types::Point::new(f64::from(x) + 0.31, f64::from(y) + 0.27)).filter(|probe| domain.contains(probe)).try_for_each(|probe| {
        let point = Point2::new(probe.x(), probe.y());
        let distances = sites.iter().map(|site| (point - site).norm_squared()).collect_vec();
        let winner = distances.iter().position_min_by(|left, right| left.total_cmp(right)).ok_or(Failure::Missing(Missing::NearestSite))?;
        let ties = distances.iter().filter(|distance| (**distance - distances[winner]).abs() < 1.0e-9).count();
        prop_assert!(ties != 1 || polygons[winner].contains(&probe), "nearest site {winner} loses {probe:?}");
        Ok::<(), TestCaseError>(())
    })?;
}
