use core::num::NonZero;
use core::{assert_matches, iter};
use std::collections::BTreeSet;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use nalgebra::{Point3, Vector3};
use nonempty_collections::NESlice;
use proptest::collection::vec;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_proximity::{Cloud, Neighborhood, ProximityError, nearest, neighbors, normals};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[property_test]
fn kd_tree_nearest_and_every_neighborhood_match_direct_euclidean_distance(
    #[strategy = vec((-5.0_f64..5.0, -5.0_f64..5.0, -5.0_f64..5.0), 1..=40)] samples: Vec<(f64, f64, f64)>,
    #[strategy = vec((-5.0_f64..5.0, -5.0_f64..5.0, -5.0_f64..5.0), 1..=5)] probes: Vec<(f64, f64, f64)>,
    #[strategy = 1_usize..=45] qty: usize,
    #[strategy = 0.0_f64..=5.0] radius: f64,
) -> Result<(), TestCaseError> {
    let points: Vec<_> = samples.into_iter().map(|(x, y, z)| Point3::new(x, y, z)).collect();
    let queries: Vec<_> = probes.into_iter().map(|(x, y, z)| Point3::new(x, y, z)).chain(points.iter().take(1).copied()).collect();
    let cloud = Cloud::new(&NESlice::try_from_slice(&points).ok_or_else(|| TestCaseError::fail("nonempty cloud"))?)?;
    let max_qty = NonZero::new(qty).ok_or_else(|| TestCaseError::fail("nonzero quantity"))?;
    let radius = PositiveFinite::try_from(radius)?;
    let nearest = nearest(&cloud, &queries)?;
    let closest = neighbors(&cloud, &queries, Neighborhood::Nearest { max_qty })?;
    let within = neighbors(&cloud, &queries, Neighborhood::Within { radius })?;
    let both = neighbors(&cloud, &queries, Neighborhood::NearestWithin { max_qty, radius })?;
    prop_assert_eq!([nearest.len(), closest.len(), within.len(), both.len()], [queries.len(); 4]);
    queries.iter().enumerate().try_for_each(|(idx, &query)| {
        let brute: Vec<_> = points.iter().map(|pt| (pt - query).norm()).sorted_by(f64::total_cmp).collect();
        let all = brute.iter().copied();
        let inside = all.clone().take_while(|&dist| dist <= radius.get());
        [
            (core::slice::from_ref(&nearest[idx]), all.clone().take(1).collect::<Vec<_>>()),
            (closest[idx].as_slice(), all.take(qty).collect()),
            (within[idx].as_slice(), inside.clone().collect()),
            (both[idx].as_slice(), inside.take(qty).collect()),
        ]
        .into_iter()
        .try_for_each(|(actual, expected)| {
            prop_assert_eq!(actual.len(), expected.len(), "query {:?}, qty {}, radius {}", query, qty, radius.get());
            prop_assert_eq!(actual.iter().map(|neighbor| neighbor.item).collect::<BTreeSet<_>>().len(), actual.len(), "duplicate neighbors {:?}", actual);
            iter::zip(actual, expected).try_for_each(|(neighbor, distance)| {
                prop_assert_eq!(neighbor.point, points[neighbor.item]);
                prop_assert!(
                    (neighbor.distance - distance).abs() < 1.0e-10 && (neighbor.distance - (neighbor.point - query).norm()).abs() < 1.0e-10,
                    "query {:?}: neighbor {:?} vs distance {}",
                    query,
                    neighbor,
                    distance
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
    let cloud = Cloud::new(&NESlice::try_from_slice(&points).ok_or(Failure::Missing(Missing::Points))?)?;
    let result = neighbors(&cloud, &[Point3::origin()], Neighborhood::Within { radius: PositiveFinite::try_from(radius)? })?;
    assert_eq!(result[0].iter().map(|neighbor| neighbor.item).collect::<Vec<_>>(), expected);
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
    let cloud = Cloud::new(&NESlice::try_from_slice(&plane).ok_or(Failure::Missing(Missing::PlaneSlice))?)?;
    let query = Point3::new(2.0, 2.0, 1.5);
    let normal = normals(&cloud, &[query], Neighborhood::Nearest { max_qty: const { NonZero::new(9).unwrap() } }, Some(viewpoint))?[0].ok_or(Failure::Missing(Missing::PlaneNormal))?;
    let expected = Vector3::new(-0.5, 0.25, 1.0).normalize() * sign;
    assert_abs_diff_eq!(normal.as_slice(), expected.as_slice(), epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn pca_normal_of_symmetric_spherical_cap_is_radial() -> Result<(), Failure> {
    let points: Vec<_> = (0..8)
        .map(|index| {
            let angle = f64::from(index) * core::f64::consts::FRAC_PI_4;
            Point3::new(0.96, 0.28 * angle.cos(), 0.28 * angle.sin())
        })
        .chain([Point3::new(1.0, 0.0, 0.0)])
        .collect();
    let cloud = Cloud::new(&NESlice::try_from_slice(&points).ok_or(Failure::Missing(Missing::SphereCap))?)?;
    let normal = normals(&cloud, &[Point3::new(1.0, 0.0, 0.0)], Neighborhood::Within { radius: as_const!(PositiveFinite, 0.3) }, Some(Point3::new(3.0, 0.0, 0.0)))?[0]
        .ok_or(Failure::Missing(Missing::SphericalNormal))?;
    assert_abs_diff_eq!(normal.as_slice(), [1.0, 0.0, 0.0].as_slice(), epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::empty_neighborhood(vec![Point3::origin()], Point3::new(100.0,100.0,100.0), 0.1)]
#[case::two_points(vec![Point3::origin(), Point3::new(1.0,0.0,0.0)], Point3::origin(), 2.0)]
#[case::collinear((0..6).map(|index| Point3::new(f64::from(index), 0.0,0.0)).collect(), Point3::origin(), 10.0)]
#[case::coincident(vec![Point3::origin(); 4], Point3::origin(), 0.1)]
fn pca_refuses_neighborhoods_without_two_independent_tangents(#[case] points: Vec<Point3<f64>>, #[case] query: Point3<f64>, #[case] radius: f64) -> Result<(), Failure> {
    let cloud = Cloud::new(&NESlice::try_from_slice(&points).ok_or(Failure::Missing(Missing::Points))?)?;
    assert_eq!(normals(&cloud, &[query], Neighborhood::Within { radius: PositiveFinite::try_from(radius)? }, None)?, vec![None]);
    Ok(())
}

#[test]
fn cloud_and_query_batches_accumulate_nonfinite_and_overflowing_indices() -> Result<(), Failure> {
    let points = [Point3::origin(), Point3::new(f64::NAN, 0.0, 0.0), Point3::new(0.0, 1.0e200, 0.0)];
    let invalid = NESlice::try_from_slice(&points).ok_or(Failure::Missing(Missing::Points))?;
    assert_matches!(Cloud::new(&invalid), Err(ProximityError::NonFinite { indices }) if indices.as_ref() == &[1, 2]);
    let valid = [Point3::origin()];
    let cloud = Cloud::new(&NESlice::try_from_slice(&valid).ok_or(Failure::Missing(Missing::CloudPoint))?)?;
    assert_matches!(nearest(&cloud, &points), Err(ProximityError::NonFinite { indices }) if indices.as_ref() == &[1, 2]);
    let hood = Neighborhood::Within { radius: as_const!(PositiveFinite, 1.0) };
    assert_matches!(neighbors(&cloud, &points, hood), Err(ProximityError::NonFinite { indices }) if indices.as_ref() == &[1, 2]);
    assert_matches!(normals(&cloud, &points, hood, Some(Point3::new(0.0,0.0,f64::INFINITY))), Err(ProximityError::NonFinite { indices }) if indices.as_ref() == &[1, 2, 3]);
    Ok(())
}
