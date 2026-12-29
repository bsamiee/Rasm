use core::num::NonZero;
use core::panic::Location;
use core::{assert_matches, iter};
use std::collections::BTreeSet;

use approx::assert_abs_diff_eq;
use itertools::{Itertools as _, izip};
use nalgebra::{Point3, Vector3, distance};
use nonempty_collections::NESlice;
use proptest::array::uniform;
use proptest::collection::vec;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_proximity::ProximityError;
use rasm_proximity::cloud::{Cloud, Decomposition, Neighborhood};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;

use crate::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SEARCH]

#[property_test]
fn kd_tree_nearest_and_every_neighborhood_match_direct_euclidean_distance(
    #[strategy = vec(uniform(-5.0_f64..5.0), 1..=40)] coordinates: Vec<[f64; 3]>,
    #[strategy = vec(uniform(-5.0_f64..5.0), 1..=5)] probes: Vec<[f64; 3]>,
    #[strategy = 1_usize..=45] qty: usize,
    #[strategy = 0.0_f64..=5.0] radius: f64,
) -> Result<(), TestCaseError> {
    let points: Vec<_> = coordinates.into_iter().map(Point3::from).collect();
    let samples = NESlice::try_from_slice(&points).ok_or_else(|| TestCaseError::fail("nonempty cloud"))?;
    let queries: Vec<_> = probes.into_iter().map(Point3::from).chain([*samples.first()]).collect();
    let cloud = Cloud::new(&samples)?;
    let max_qty = NonZero::new(qty).ok_or_else(|| TestCaseError::fail("nonzero quantity"))?;
    let radius = PositiveFinite::try_from(radius)?;
    let nearest = cloud.nearest(&queries)?;
    let closest = cloud.neighbors(&queries, Neighborhood::Nearest { max_qty })?;
    let within = cloud.neighbors(&queries, Neighborhood::Within { radius })?;
    let both = cloud.neighbors(&queries, Neighborhood::NearestWithin { max_qty, radius })?;
    prop_assert_eq!([nearest.len(), closest.len(), within.len(), both.len()], [queries.len(); 4]);
    izip!(&queries, &nearest, &closest, &within, &both).try_for_each(|(query, nearest, closest, within, both)| {
        let brute: Vec<_> = samples.iter().map(|point| distance(point, query)).sorted_by(f64::total_cmp).collect();
        let inside = &brute[..brute.partition_point(|&distance| distance <= radius.get())];
        [(core::slice::from_ref(nearest), &brute[..1]), (closest.as_slice(), &brute[..qty.min(brute.len())]), (within.as_slice(), inside), (both.as_slice(), &inside[..qty.min(inside.len())])]
            .into_iter()
            .try_for_each(|(actual, expected)| {
                prop_assert_eq!(actual.len(), expected.len(), "query {:?}, qty {}, radius {}", query, qty, radius.get());
                prop_assert_eq!(actual.iter().map(|neighbor| neighbor.item).collect::<BTreeSet<_>>().len(), actual.len(), "duplicate neighbors {:?}", actual);
                iter::zip(actual, expected).try_for_each(|(neighbor, &expected)| {
                    prop_assert_eq!(neighbor.point, samples[neighbor.item]);
                    prop_assert!(
                        (neighbor.distance - expected).abs() < 1.0e-10 && (neighbor.distance - distance(&neighbor.point, query)).abs() < 1.0e-10,
                        "query {:?}: neighbor {:?} vs distance {}",
                        query,
                        neighbor,
                        expected
                    );
                    Ok(())
                })
            })
    })
}

#[rstest]
#[case::zero(0.0, vec![0])]
#[case::at_radius(1.0, vec![0, 1])]
fn radius_includes_exact_boundary_and_returns_original_indices(#[case] radius: f64, #[case] expected: Vec<usize>) -> Result<(), Failure> {
    let points = [Point3::origin(), Point3::new(1.0, 0.0, 0.0), Point3::new(0.0, 3.0, 0.0)];
    let cloud = Cloud::new(&NESlice::try_from_slice(&points).ok_or(Location::caller())?)?;
    let result = cloud.neighbors(&[Point3::origin()], Neighborhood::Within { radius: PositiveFinite::try_from(radius)? })?;
    assert!(result[0].iter().map(|neighbor| neighbor.item).eq(expected));
    Ok(())
}

// --- [NORMALS]

#[test]
fn pca_normal_of_symmetric_spherical_cap_is_radial() -> Result<(), Failure> {
    let points: Vec<_> = (0..8)
        .map(|index| {
            let angle = f64::from(index) * core::f64::consts::FRAC_PI_4;
            Point3::new(0.96, 0.28 * angle.cos(), 0.28 * angle.sin())
        })
        .chain([Point3::new(1.0, 0.0, 0.0)])
        .collect();
    let cloud = Cloud::new(&NESlice::try_from_slice(&points).ok_or(Location::caller())?)?;
    let normal = cloud.normals(&[Point3::new(1.0, 0.0, 0.0)], Neighborhood::Within { radius: as_const!(PositiveFinite, 0.3) }, Decomposition { .. }, Some(Point3::new(3.0, 0.0, 0.0)))?[0]
        .ok_or(Location::caller())?;
    assert_abs_diff_eq!(normal.as_slice(), [1.0, 0.0, 0.0].as_slice(), epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::above(Point3::new(2.0, 2.0, 10.0), 1.0)]
#[case::below(Point3::new(2.0, 2.0, -10.0), -1.0)]
fn pca_normals_recovers_oblique_plane_and_orients_to_viewpoint(#[case] viewpoint: Point3<f64>, #[case] sign: f64) -> Result<(), Failure> {
    let plane: Vec<_> = (0..5)
        .cartesian_product(0..5)
        .map(|(row, col)| {
            let (x, y) = (f64::from(row), f64::from(col));
            Point3::new(x, y, (-0.25_f64).mul_add(y, 0.5_f64.mul_add(x, 1.0)))
        })
        .collect();
    let cloud = Cloud::new(&NESlice::try_from_slice(&plane).ok_or(Location::caller())?)?;
    let query = Point3::new(2.0, 2.0, 1.5);
    let normal = cloud.normals(&[query], Neighborhood::Nearest { max_qty: const { NonZero::new(9).unwrap() } }, Decomposition { .. }, Some(viewpoint))?[0].ok_or(Location::caller())?;
    let expected = Vector3::new(-0.5, 0.25, 1.0).normalize() * sign;
    assert_abs_diff_eq!(normal.as_slice(), expected.as_slice(), epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::empty_neighborhood(vec![Point3::origin()], Point3::new(100.0,100.0,100.0), 0.1)]
#[case::two_points(vec![Point3::origin(), Point3::new(1.0,0.0,0.0)], Point3::origin(), 2.0)]
#[case::collinear((0..6).map(|index| Point3::new(f64::from(index), 0.0,0.0)).collect(), Point3::origin(), 10.0)]
#[case::coincident(vec![Point3::origin(); 4], Point3::origin(), 0.1)]
fn pca_refuses_neighborhoods_without_two_independent_tangents(#[case] points: Vec<Point3<f64>>, #[case] query: Point3<f64>, #[case] radius: f64) -> Result<(), Failure> {
    let cloud = Cloud::new(&NESlice::try_from_slice(&points).ok_or(Location::caller())?)?;
    assert_eq!(cloud.normals(&[query], Neighborhood::Within { radius: PositiveFinite::try_from(radius)? }, Decomposition { .. }, None)?, vec![None]);
    Ok(())
}

// --- [INVALID_INPUTS]

#[test]
fn cloud_and_query_batches_accumulate_nonfinite_and_overflowing_indices() -> Result<(), Failure> {
    let points = [Point3::origin(), Point3::new(f64::NAN, 0.0, 0.0), Point3::new(0.0, 1.0e200, 0.0)];
    let invalid = NESlice::try_from_slice(&points).ok_or(Location::caller())?;
    assert_matches!(Cloud::new(&invalid), Err(ProximityError::NonFinite { indices }) if indices.as_ref() == &[1, 2]);
    let valid = [Point3::origin()];
    let cloud = Cloud::new(&NESlice::try_from_slice(&valid).ok_or(Location::caller())?)?;
    assert_matches!(cloud.nearest(&points), Err(ProximityError::NonFinite { indices }) if indices.as_ref() == &[1, 2]);
    let hood = Neighborhood::Within { radius: as_const!(PositiveFinite, 1.0) };
    assert_matches!(cloud.neighbors(&points, hood), Err(ProximityError::NonFinite { indices }) if indices.as_ref() == &[1, 2]);
    assert_matches!(cloud.normals(&points, hood, Decomposition { .. }, Some(Point3::new(0.0,0.0,f64::INFINITY))), Err(ProximityError::NonFinite { indices }) if indices.as_ref() == &[1, 2, 3]);
    Ok(())
}
