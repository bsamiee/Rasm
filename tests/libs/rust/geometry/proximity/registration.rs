use core::num::NonZero;
use core::panic::Location;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use itertools::{izip, process_results};
use nalgebra::{Isometry3, Point3, Translation3, UnitQuaternion, Vector3};
use nonempty_collections::NESlice;
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use proptest::array::uniform;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, property_test};
use rasm_proximity::cloud::{Cloud, Decomposition, Neighborhood};
use rasm_proximity::registration::{Icp, Kernel, Shortfall, Target, fit, register};
use rasm_proximity::{Assembly, ProximityError};
use rasm_stats::OpenUnitInterval;
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

fn sample_grid() -> [Point3<f64>; 16] {
    let coordinates = [0.0_f64, 1.0, 2.0, 3.0];
    core::array::from_fn(|index| {
        let x = coordinates[index / coordinates.len()];
        let y = coordinates[index % coordinates.len()];
        Point3::new(x, y, (0.1 * x).mul_add(x, 0.25 * (x * y).sin()))
    })
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [RIGID_FIT]

#[property_test]
fn kabsch_fit_recovers_exact_rigid_isometry_with_positive_determinant(
    #[strategy = uniform(-5.0_f64..5.0)] translation: [f64; 3],
    #[strategy = uniform(-3.0_f64..3.0)] rotation: [f64; 3],
    #[strategy = uniform(0.1_f64..5.0)] weights: [f64; 16],
) -> Result<(), TestCaseError> {
    let source = sample_grid();
    let truth = Isometry3::from_parts(Translation3::from(translation), UnitQuaternion::from_scaled_axis(Vector3::from(rotation)));
    let weights = weights.try_map(StrictlyPositiveFinite::try_from)?;
    let target = source.map(|point| truth * point);
    let recovered = fit(izip!(source, target, weights), Decomposition { .. }).ok_or_else(|| TestCaseError::fail("nondegenerate cloud fits"))?;
    let det = recovered.rotation.to_rotation_matrix().matrix().determinant();
    prop_assert!((det - 1.0).abs() < 1.0e-12, "proper rotation determinant: {}", det);
    prop_assert!(
        (recovered.translation.vector - truth.translation.vector).norm() < 1.0e-12 && recovered.rotation.angle_to(&truth.rotation) < 1.0e-12,
        "recovered {:?}, ground truth {:?}",
        recovered,
        truth
    );
    Ok(())
}

#[test]
fn kabsch_reflection_is_replaced_by_minimum_proper_rotation() -> Result<(), Failure> {
    let weight = as_const!(StrictlyPositiveFinite, 1.0);
    let corners = [Point3::new(1.0, 0.0, 0.0), Point3::new(-1.0, 0.0, 0.0), Point3::new(0.0, 2.0, 0.0), Point3::new(0.0, -2.0, 0.0), Point3::new(0.0, 0.0, 3.0), Point3::new(0.0, 0.0, -3.0)];
    let mirrored = corners.map(|point| (point, Point3::new(-point.x, point.y, point.z), weight));
    let proper = fit(mirrored, Decomposition { .. }).ok_or(Location::caller())?;
    assert_abs_diff_eq!(proper.rotation.to_rotation_matrix().matrix().determinant(), 1.0, epsilon = 1.0e-12);
    let error: f64 = mirrored.into_iter().map(|(source, target, _)| (proper * source - target).norm_squared()).sum();
    assert_abs_diff_eq!(error, 8.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(proper.translation.vector.norm(), 0.0, epsilon = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::empty(vec![])]
#[case::coincident(vec![Point3::origin();4])]
#[case::collinear(vec![Point3::origin(),Point3::new(1.0,0.0,0.0),Point3::new(2.0,0.0,0.0)])]
fn kabsch_refuses_underconstrained_rigid_transform(#[case] points: Vec<Point3<f64>>) {
    let weight = as_const!(StrictlyPositiveFinite, 1.0);
    let translation = Vector3::new(0.5, 1.0, 2.0);
    assert_eq!(fit(points.into_iter().map(|point| (point, point + translation, weight)), Decomposition { .. }), None);
}

// --- [CONVERGENCE]

#[rstest]
#[case::plain(None)]
#[case::huber(Some(Kernel::Huber as fn(StrictlyPositiveFinite) -> Kernel))]
#[case::tukey(Some(Kernel::Tukey as fn(StrictlyPositiveFinite) -> Kernel))]
fn icp_converges_on_first_iteration_for_exact_fit(#[case] kernel: Option<fn(StrictlyPositiveFinite) -> Kernel>) -> Result<(), Failure> {
    let source = sample_grid();
    let truth = Isometry3::from_parts(Translation3::new(0.15, -0.1, 0.08), UnitQuaternion::from_scaled_axis(Vector3::new(0.05, -0.04, 0.03)));
    let target = source.map(|point| truth * point);
    let target = Cloud::new(&NESlice::try_from_slice(&target).ok_or(Location::caller())?)?;
    let scale = as_const!(StrictlyPositiveFinite, 1.0e-6);
    let mut steps = register(Target::Cloud(&target), NESlice::try_from_slice(&source).ok_or(Location::caller())?, truth, Icp {
        iterations: NonZero::<usize>::MIN,
        tolerance: OpenUnitInterval::try_new(1.0e-6)?,
        kernel: kernel.map(|kernel| kernel(scale)),
        ..
    });
    let result = steps.next().ok_or(Location::caller())??;
    assert_matches!(steps.next(), None);
    assert_eq!((result.iterations.get(), result.matched.get(), result.converged), (1, source.len(), true));
    assert_abs_diff_eq!(result.rms, 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!((result.pose.translation.vector - truth.translation.vector).norm(), 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(result.pose.rotation.angle_to(&truth.rotation), 0.0, epsilon = 1.0e-12);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(48))]
fn cloud_icp_recovers_pose_from_nearby_initial_guess(
    #[strategy = -0.14_f64..0.14] tx: f64,
    #[strategy = -0.14_f64..0.14] ty: f64,
    #[strategy = -0.1_f64..0.1] tz: f64,
    #[strategy = uniform(-0.05_f64..0.05)] rotation: [f64; 3],
    #[strategy = proptest::sample::select(vec![None, Some(Neighborhood::Nearest { max_qty: const { NonZero::new(6).unwrap() } })])] planes: Option<Neighborhood>,
) -> Result<(), TestCaseError> {
    let source = sample_grid();
    let truth = Isometry3::from_parts(Translation3::new(tx, ty, tz), UnitQuaternion::from_scaled_axis(Vector3::from(rotation)));
    let target = source.map(|point| truth * point);
    let target = Cloud::new(&NESlice::try_from_slice(&target).ok_or_else(|| TestCaseError::fail("target"))?)?;
    let target = planes.map_or(Target::Cloud(&target), |hood| Target::CloudPlanes(&target, hood));
    let steps = register(target, NESlice::try_from_slice(&source).ok_or_else(|| TestCaseError::fail("source"))?, Isometry3::identity(), Icp {
        iterations: const { NonZero::new(40).unwrap() },
        tolerance: OpenUnitInterval::try_new(1.0e-10)?,
        ..
    });
    let result = process_results(steps, |steps| steps.last()).map_err(Failure::from)?.ok_or_else(|| TestCaseError::fail("at least one iteration"))?;
    prop_assert!(result.converged, "registration did not converge: {:?}", result);
    prop_assert!((result.pose.translation.vector - truth.translation.vector).norm() < 1.0e-7 && result.pose.rotation.angle_to(&truth.rotation) < 1.0e-7, "ICP pose {:?} vs {:?}", result, truth);
    prop_assert!(result.rms < 1.0e-8, "ICP residual {}", result.rms);
    Ok(())
}

#[rstest]
#[case::point(false)]
#[case::plane(true)]
fn assembly_icp_recovers_pose_against_three_independent_box_faces(#[case] planes: bool) -> Result<(), Failure> {
    let assembly = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), SharedShape::cuboid(1.0, 1.0, 1.0))])?;
    let target = [
        Point3::new(1.0, 0.2, 0.3),
        Point3::new(1.0, -0.4, 0.1),
        Point3::new(1.0, 0.5, -0.3),
        Point3::new(0.2, 1.0, -0.2),
        Point3::new(-0.3, 1.0, 0.4),
        Point3::new(0.4, 1.0, 0.5),
        Point3::new(0.1, -0.2, 1.0),
        Point3::new(-0.4, 0.3, 1.0),
        Point3::new(0.4, 0.4, 1.0),
    ];
    let truth = Isometry3::translation(0.10, -0.08, 0.06);
    let inverse = truth.inverse();
    let source = target.map(|pt| inverse * pt);
    let surface = if planes { Target::SurfacePlanes(&assembly) } else { Target::Assembly(&assembly) };
    let result = register(surface, NESlice::try_from_slice(&source).ok_or(Location::caller())?, Isometry3::identity(), Icp {
        iterations: const { NonZero::new(400).unwrap() },
        tolerance: OpenUnitInterval::try_new(1.0e-10)?,
        ..
    })
    .last()
    .ok_or(Location::caller())??;
    assert_abs_diff_eq!((result.pose.translation.vector - truth.translation.vector).norm(), 0.0, epsilon = 1.0e-5);
    assert_abs_diff_eq!(result.pose.rotation.angle_to(&truth.rotation), 0.0, epsilon = 1.0e-5);
    assert_abs_diff_eq!(result.rms, 0.0, epsilon = 1.0e-6);
    Ok(())
}

// --- [ROBUSTNESS]

#[rstest]
#[case::huber(Kernel::Huber, 0.25, 0.26, (0.0144_f64).sqrt())]
#[case::tukey(Kernel::Tukey, 0.6, 1567.0/7230.0, 0.3*(991_232.0_f64).sqrt()/4338.0)]
fn robust_icp_one_step_uses_weighted_centroid_of_symmetric_correspondences(
    #[case] kernel: fn(StrictlyPositiveFinite) -> Kernel,
    #[case] scale: f64,
    #[case] shift: f64,
    #[case] rms: f64,
) -> Result<(), Failure> {
    let source = [Point3::new(-3.0, 0.0, 0.0), Point3::new(3.0, 0.0, 0.0), Point3::new(0.0, -4.0, 0.0), Point3::new(0.0, 4.0, 0.0), Point3::new(0.0, 0.0, -5.0), Point3::new(0.0, 0.0, 5.0)];
    let target = iter::zip(&source, [0.5, 0.5, 0.2, 0.2, 0.2, 0.2]).map(|(pt, dx)| pt + Vector3::new(dx, 0.0, 0.0)).collect::<Vec<_>>();
    let target = Cloud::new(&NESlice::try_from_slice(&target).ok_or(Location::caller())?)?;
    let result = register(Target::Cloud(&target), NESlice::try_from_slice(&source).ok_or(Location::caller())?, Isometry3::identity(), Icp {
        iterations: NonZero::<usize>::MIN,
        tolerance: OpenUnitInterval::try_new(1.0e-10)?,
        kernel: Some(kernel(StrictlyPositiveFinite::try_from(scale)?)),
        ..
    })
    .next()
    .ok_or(Location::caller())??;
    assert_eq!(result.matched.get(), source.len());
    assert_abs_diff_eq!(result.pose.translation.vector.as_slice(), [shift, 0.0, 0.0].as_slice(), epsilon = 1.0e-12);
    assert_abs_diff_eq!(result.pose.rotation.angle(), 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(result.rms, rms, epsilon = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::trimmed_huber(0.85, Kernel::Huber, 15)]
#[case::tukey_rejects_outlier_without_trimming(0.99, Kernel::Tukey, 16)]
fn robust_icp_recovers_pose_despite_a_remote_outlier(#[case] overlap: f64, #[case] kernel: fn(StrictlyPositiveFinite) -> Kernel, #[case] matched: usize) -> Result<(), Failure> {
    let source = sample_grid();
    let truth = Isometry3::translation(0.15, -0.1, 0.08);
    let target_points = source.map(|point| truth * point);
    let target = Cloud::new(&NESlice::try_from_slice(&target_points).ok_or(Location::caller())?)?;
    let contaminated = source.iter().copied().chain([Point3::new(50.0, 50.0, 50.0)]).collect::<Vec<_>>();
    let scale = as_const!(StrictlyPositiveFinite, 0.5);
    let result = register(Target::Cloud(&target), NESlice::try_from_slice(&contaminated).ok_or(Location::caller())?, Isometry3::identity(), Icp {
        iterations: const { NonZero::new(40).unwrap() },
        tolerance: OpenUnitInterval::try_new(1.0e-8)?,
        overlap: Some(OpenUnitInterval::try_new(overlap)?),
        kernel: Some(kernel(scale)),
        ..
    })
    .last()
    .ok_or(Location::caller())??;
    assert!(result.converged, "robust registration: {result:?}");
    assert_abs_diff_eq!((result.pose.translation.vector - truth.translation.vector).norm(), 0.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(result.pose.rotation.angle_to(&truth.rotation), 0.0, epsilon = 1.0e-7);
    assert_eq!(result.matched.get(), matched);
    Ok(())
}

// --- [FAILURES]

#[test]
fn icp_rejects_nonfinite_initial_pose_before_correspondence() -> Result<(), Failure> {
    let points = sample_grid();
    let slice = NESlice::try_from_slice(&points).ok_or(Location::caller())?;
    let cloud = Cloud::new(&slice)?;
    let initial = Isometry3::translation(f64::INFINITY, 0.0, 0.0);
    let results = register(Target::Cloud(&cloud), slice, initial, Icp { iterations: NonZero::<usize>::MIN, tolerance: OpenUnitInterval::try_new(1.0e-6)?, .. }).collect::<Vec<_>>();
    assert_matches!(results.as_slice(), [Err(errors)] if matches!(errors.as_ref(), [ProximityError::Pose { pose }] if pose.translation.vector.x.is_infinite()));
    Ok(())
}

#[rstest]
#[case::unmatched(Isometry3::translation(100.0, 0.0, 0.0), Shortfall::Unmatched)]
#[case::degenerate(Isometry3::identity(), Shortfall::Degenerate)]
fn icp_reports_shortfall_in_iteration_one(#[case] initial: Isometry3<f64>, #[case] expected: Shortfall) -> Result<(), Failure> {
    let points = [Point3::origin(), Point3::new(1.0, 0.0, 0.0), Point3::new(2.0, 0.0, 0.0)];
    let slice = NESlice::try_from_slice(&points).ok_or(Location::caller())?;
    let cloud = Cloud::new(&slice)?;
    let results = register(Target::Cloud(&cloud), slice, initial, Icp {
        iterations: const { NonZero::new(3).unwrap() },
        tolerance: OpenUnitInterval::try_new(1.0e-6)?,
        max_correspondence_distance: Some(as_const!(PositiveFinite, 0.01)),
        ..
    })
    .collect::<Vec<_>>();
    assert_matches!(results.as_slice(), [Err(errors)] if matches!(errors.as_ref(), [ProximityError::Unfitted { iteration, shortfall }] if iteration.get() == 1 && *shortfall == expected));
    Ok(())
}
