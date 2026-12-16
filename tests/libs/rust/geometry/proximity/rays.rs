use core::ops::Bound;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use nalgebra::{Isometry3, Point3, Translation3, Unit, UnitQuaternion, Vector3};
use parry3d_f64::math::{Pose, Vector};
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::query::{self, Ray, ShapeCastOptions};
use parry3d_f64::shape::SharedShape;
use proptest::collection::vec;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_proximity::{Assembly, ProximityError, rays};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;

use crate::queries::shape_items;
use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[property_test]
fn bvh_ray_queries_match_unpruned_shape_casts(
    #[strategy = shape_items()] items: Vec<(Isometry3<f64>, SharedShape)>,
    #[strategy = vec((-2.0_f64..2.0, -2.0_f64..2.0), 3..=6)] targets: Vec<(f64, f64)>,
    #[strategy = 0.0_f64..15.0] reach: f64,
) -> Result<(), TestCaseError> {
    let assembly = Assembly::new(BvhBuildStrategy::Binned, items.clone()).map_err(Failure::from)?;
    let max = PositiveFinite::try_from(reach)?;
    let inputs: Vec<_> = targets
        .into_iter()
        .map(|(y, z)| Point3::new(-8.0, y, z))
        .chain(items.iter().map(|(pose, _)| Point3::from(pose.translation.vector) + Vector3::new(0.04, 0.03, 0.02)))
        .map(|origin| (origin, Vector3::x_axis(), ..max))
        .collect();
    let hits = rays::hits(&assembly, inputs.clone())?;
    let occluded = rays::occluded(&assembly, inputs.clone())?;
    let crossings = rays::crossings(&assembly, inputs.clone())?;
    prop_assert_eq!([hits.len(), occluded.len(), crossings.len()], [inputs.len(); 3]);
    inputs.iter().enumerate().try_for_each(|(idx, &(origin, dir, _))| {
        let ray = Ray::new(Vector::from(origin), Vector::from(dir.into_inner()));
        let brute = items
            .iter()
            .enumerate()
            .filter_map(|(element, (pose, shape))| shape.cast_ray_and_get_normal(&Pose::from(*pose), &ray, reach, false).filter(|hit| hit.time_of_impact < reach).map(|hit| (element, hit)))
            .sorted_by(|(left, left_hit), (right, right_hit)| left_hit.time_of_impact.total_cmp(&right_hit.time_of_impact).then(left.cmp(right)))
            .collect::<Vec<_>>();
        let solid_hit = items.iter().any(|(pose, shape)| shape.cast_ray(&Pose::from(*pose), &ray, reach, true).is_some_and(|time| time < reach));
        prop_assert_eq!(occluded[idx], solid_hit, "solid occlusion from {:?}", origin);
        prop_assert_eq!(crossings[idx].iter().map(|hit| hit.element).collect::<Vec<_>>(), brute.iter().map(|(element, _)| *element).collect::<Vec<_>>());
        iter::zip(&crossings[idx], &brute).try_for_each(|(actual, (_, expected))| {
            prop_assert!((actual.time_of_impact - expected.time_of_impact).abs() < 1.0e-9, "ray from {:?}: {:?} vs {:?}", origin, actual, expected);
            prop_assert!((actual.point - Point3::from(ray.point_at(expected.time_of_impact))).norm() < 1.0e-9, "ray witness {:?}", actual);
            prop_assert!((actual.normal - Vector3::from(expected.normal)).norm() < 1.0e-9, "ray normal {:?} vs {:?}", actual, expected);
            prop_assert_eq!((actual.subshape, actual.feature), (expected.subshape, expected.feature));
            Ok(())
        })?;
        match (hits[idx], brute.first()) {
            (Some(hit), Some((_, wanted))) => {
                let expected = brute.iter().find(|(element, _)| *element == hit.element).ok_or_else(|| TestCaseError::fail(format!("unseen hit {hit:?}")))?.1;
                prop_assert!((expected.time_of_impact - wanted.time_of_impact).abs() < 1.0e-9, "nearest hit {:?} vs {:?}", hit, wanted);
                prop_assert!((hit.time_of_impact - expected.time_of_impact).abs() < 1.0e-9, "hit timing {:?} vs {:?}", hit, expected);
                prop_assert!(
                    (hit.point - Point3::from(ray.point_at(expected.time_of_impact))).norm() < 1.0e-9 && (hit.normal - Vector3::from(expected.normal)).norm() < 1.0e-9,
                    "nearest hit witnesses {:?}",
                    hit
                );
                prop_assert_eq!((hit.subshape, hit.feature), (expected.subshape, expected.feature));
                Ok(())
            }
            (None, None) => Ok(()),
            (actual @ Some(_), expected @ None) | (actual @ None, expected @ Some(_)) => Err(TestCaseError::fail(format!("ray {origin:?}: {actual:?} vs {expected:?}"))),
        }
    })
}

#[property_test]
fn swept_bvh_matches_nearest_unpruned_shape_cast(
    #[strategy = shape_items()] items: Vec<(Isometry3<f64>, SharedShape)>,
    #[strategy = -3.0_f64..3.0] y: f64,
    #[strategy = -3.0_f64..3.0] z: f64,
    #[strategy = 0.0_f64..0.8] clearance: f64,
    #[strategy = 1.0_f64..16.0] reach: f64,
    #[strategy = proptest::sample::select(vec![SharedShape::ball(0.4), SharedShape::cuboid(0.2, 0.4, 0.5)])] body: SharedShape,
) -> Result<(), TestCaseError> {
    let assembly = Assembly::new(BvhBuildStrategy::Binned, items.clone()).map_err(Failure::from)?;
    let pose = Isometry3::from_parts(Translation3::new(-8.0, y, z), UnitQuaternion::from_scaled_axis(Vector3::new(0.1, 0.4, 0.2)));
    let options = ShapeCastOptions { max_time_of_impact: reach, target_distance: clearance, ..ShapeCastOptions::default() };
    let brute = items
        .iter()
        .enumerate()
        .map(|(element, (target_pose, target_shape))| {
            query::cast_shapes(&Pose::from(pose), Vector::X, &*body, &Pose::from(*target_pose), Vector::ZERO, &**target_shape, options)
                .map(|candidate| candidate.filter(|hit| hit.time_of_impact < reach).map(|hit| (element, hit)))
        })
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .flatten()
        .collect::<Vec<_>>();
    let result = rays::sweeps(&assembly, PositiveFinite::try_from(clearance)?, [(pose, body, Vector3::x_axis(), ..PositiveFinite::try_from(reach)?)]).map_err(Failure::from)?;
    let min = brute.iter().map(|entry| entry.1.time_of_impact).min_by(f64::total_cmp);
    prop_assert_eq!(result.len(), 1);
    prop_assert_eq!(result[0].is_some(), min.is_some(), "sweep {:?} vs {:?}", result, brute);
    result[0].zip(min).map_or(Ok(()), |(hit, min)| {
        let expected = brute.iter().find(|entry| entry.0 == hit.element).ok_or_else(|| TestCaseError::fail(format!("unexpected sweep {hit:?}")))?.1;
        prop_assert!((hit.time_of_impact - min).abs() < 1.0e-7 && (expected.time_of_impact - min).abs() < 1.0e-7, "nearest swept hit {:?} vs {:?}", hit, expected);
        let stepped = Isometry3::translation(expected.time_of_impact, 0.0, 0.0) * pose;
        let witness1 = Pose::from(stepped).transform_point(expected.witness1);
        let witness2 = Pose::from(items[hit.element].0).transform_point(expected.witness2);
        prop_assert!(
            (hit.points[0] - Point3::from(witness1)).norm() < 1.0e-7 && (hit.points[1] - Point3::from(witness2)).norm() < 1.0e-7,
            "sweep witnesses {:?} vs {:?}, {:?}",
            hit,
            witness1,
            witness2
        );
        prop_assert!((hit.normal - Vector3::from(Pose::from(pose).transform_vector(expected.normal1))).norm() < 1.0e-7, "swept normal {:?}", hit);
        prop_assert_eq!((hit.status, hit.subshapes), (expected.status, [expected.subshape1, expected.subshape2]));
        Ok(())
    })
}

#[rstest]
#[case::unbounded(Bound::Unbounded, Bound::Unbounded, Some(4.0))]
#[case::included_exact_end(Bound::Included(0.0), Bound::Included(4.0), Some(4.0))]
#[case::one_point_closed_interval(Bound::Included(4.0), Bound::Included(4.0), Some(4.0))]
#[case::excluded_exact_end(Bound::Included(0.0), Bound::Excluded(4.0), None)]
#[case::excluded_start_before_hit(Bound::Excluded(2.0), Bound::Included(6.0), Some(4.0))]
#[case::empty_interval(Bound::Included(4.0), Bound::Excluded(4.0), None)]
#[case::empty_excluded_start(Bound::Excluded(4.0), Bound::Included(4.0), None)]
#[case::inverted_interval(Bound::Included(6.0), Bound::Included(2.0), None)]
#[case::max_included(Bound::Included(0.0), Bound::Included(f64::MAX), Some(4.0))]
fn ray_range_bounds_matrix_controls_hit_inclusion(#[case] start: Bound<f64>, #[case] end: Bound<f64>, #[case] expected: Option<f64>) -> Result<(), Failure> {
    let assembly = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::translation(5.0, 0.0, 0.0), SharedShape::cuboid(1.0, 1.0, 1.0))])?;
    let map_bound = |bound: Bound<f64>| -> Result<Bound<PositiveFinite>, Failure> {
        Ok(match bound {
            Bound::Included(value) => Bound::Included(PositiveFinite::try_from(value)?),
            Bound::Excluded(value) => Bound::Excluded(PositiveFinite::try_from(value)?),
            Bound::Unbounded => Bound::Unbounded,
        })
    };
    let ray = [(Point3::origin(), Vector3::x_axis(), (map_bound(start)?, map_bound(end)?))];
    let hit = rays::hits(&assembly, ray)?[0];
    let crossings = rays::crossings(&assembly, ray)?;
    assert_eq!(rays::occluded(&assembly, ray)?, vec![expected.is_some()]);
    match (hit, expected) {
        (Some(actual), Some(want)) => {
            assert_abs_diff_eq!(actual.time_of_impact, want, epsilon = 1.0e-10);
            assert_eq!(actual.element, 0);
            assert_abs_diff_eq!(actual.point.coords.as_slice(), [4.0, 0.0, 0.0].as_slice(), epsilon = 1.0e-10);
            assert_eq!(crossings, vec![vec![actual]]);
            Ok(())
        }
        (None, None) => {
            assert_eq!(crossings, vec![vec![]]);
            Ok(())
        }
        (Some(_), None) => Err(Failure::Missing(Missing::ExcludedRayHit)),
        (None, Some(_)) => Err(Failure::Missing(Missing::IncludedRayHit)),
    }
}

#[test]
fn zero_length_closed_ray_at_exit_includes_the_surface_crossing() -> Result<(), Failure> {
    let wall = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), SharedShape::ball(1.0))])?;
    let zero = as_const!(PositiveFinite, 0.0);
    let ray = [(Point3::new(1.0, 0.0, 0.0), Vector3::x_axis(), zero..=zero)];
    let hit = rays::hits(&wall, ray.clone())?[0].ok_or(Failure::Missing(Missing::SurfaceHitAtZero))?;
    assert_abs_diff_eq!(hit.time_of_impact, 0.0, epsilon = 0.0);
    assert_eq!(hit.point, Point3::new(1.0, 0.0, 0.0));
    assert_eq!(rays::crossings(&wall, ray.clone())?, vec![vec![hit]]);
    assert_eq!(rays::occluded(&wall, ray)?, vec![true]);
    Ok(())
}

#[test]
fn occlusion_is_solid_even_when_surface_exit_is_outside_the_range() -> Result<(), Failure> {
    let wall = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), SharedShape::ball(1.0))])?;
    let ray = [(Point3::origin(), Vector3::x_axis(), ..as_const!(PositiveFinite, 0.5))];
    assert_eq!(rays::occluded(&wall, ray)?, vec![true]);
    assert_eq!(rays::hits(&wall, ray)?, vec![None]);
    assert_eq!(rays::crossings(&wall, ray)?, vec![vec![]]);
    Ok(())
}

#[test]
fn sweep_time_is_gap_minus_clearance_in_original_ray_coordinates() -> Result<(), Failure> {
    let wall = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::translation(10.0, 0.0, 0.0), SharedShape::cuboid(1.0, 5.0, 5.0))])?;
    let hit =
        rays::sweeps(&wall, as_const!(PositiveFinite, 0.5), [(Isometry3::identity(), SharedShape::ball(1.0), Vector3::x_axis(), as_const!(PositiveFinite, 2.0)..=as_const!(PositiveFinite, 7.5))])?[0]
            .ok_or(Failure::Missing(Missing::SweepHit))?;
    assert_abs_diff_eq!(hit.time_of_impact, 7.5, epsilon = 1.0e-8);
    assert_eq!(hit.element, 0);
    assert_abs_diff_eq!(hit.points[0].x, 8.5, epsilon = 1.0e-8);
    assert_abs_diff_eq!(hit.points[1].x, 9.0, epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn ray_and_sweep_batches_refuse_nonfinite_inputs_with_indices() -> Result<(), Failure> {
    let wall = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), SharedShape::ball(1.0))])?;
    let inputs = [(Point3::origin(), Vector3::x_axis(), ..), (Point3::new(f64::NAN, 0.0, 0.0), Vector3::x_axis(), ..), (Point3::new(1.0e200, 0.0, 0.0), Vector3::x_axis(), ..)];
    assert_matches!(rays::hits(&wall,inputs),Err(ProximityError::NonFinite {indices}) if indices.as_ref() == &[1,2]);
    assert_matches!(rays::occluded(&wall,inputs),Err(ProximityError::NonFinite {indices}) if indices.as_ref() == &[1,2]);
    assert_matches!(rays::crossings(&wall,inputs),Err(ProximityError::NonFinite {indices}) if indices.as_ref() == &[1,2]);
    let body = |x| (Isometry3::translation(x, 0.0, 0.0), SharedShape::ball(0.4), Unit::new_normalize(Vector3::x()), ..);
    let refused = rays::sweeps(&wall, as_const!(PositiveFinite, 0.0), [body(0.0), body(f64::NAN), body(1.0e200)]);
    assert_matches!(refused, Err(errors) if matches!(errors.as_ref(),[ProximityError::NonFinite {indices}] if indices.as_ref() == &[1,2]));
    Ok(())
}
