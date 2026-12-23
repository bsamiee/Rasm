use core::f64::consts::PI;
use core::num::NonZero;
use core::panic::Location;
use core::range::RangeInclusive;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use nalgebra::DMatrix;
use nonempty_collections::nebtm;
use rand::SeedableRng as _;
use rand::rngs::StdRng;
use rasm_stats::errors::{Moment, Sample};
use rasm_stats::sampling::Window;
use rasm_stats::sensitivity::{Levels, LevelsError, Morris, Saltelli};
use rasm_stats::{Bounds, StatsError};
use rstest::rstest;

use crate::errors::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

// --- [MORRIS]

#[rstest]
#[case::zero(0, LevelsError::GreaterOrEqualViolated)]
#[case::odd(3, LevelsError::PredicateViolated)]
fn morris_requires_even_grid_levels_of_at_least_two(#[case] levels: u16, #[case] expected: LevelsError) {
    assert_matches!(Levels::try_new(levels), Err(error) if error == expected, "levels {levels}");
}

#[test]
fn morris_trajectories_visit_each_dimension_once_and_surplus_selects_complete_candidates() -> Result<(), Failure> {
    let bounds = Bounds::try_new(RangeInclusive { start: 0.0, last: 1.0 })?;
    let space = nebtm!["a" => bounds, "b" => bounds, "c" => bounds];
    let levels = Levels::try_new(4)?;
    let all = Morris::new(&space, const { NonZero::new(14).unwrap() }, None, levels, &mut StdRng::seed_from_u64(73));
    let chosen = Morris::new(&space, const { NonZero::new(5).unwrap() }, Some(const { NonZero::new(9).unwrap() }), levels, &mut StdRng::seed_from_u64(73));
    let points = &chosen.points;
    assert_eq!((all.points.nrows(), points.shape()), (3, (3, 20)));
    assert!(points.iter().all(|coordinate| (0.0..=1.0).contains(coordinate) && (coordinate * 3.0 - (coordinate * 3.0).round()).abs() < 1.0e-12), "four-level design lies on its grid");
    let [candidates, trajectories] = [&all.points, points].map(|matrix| matrix.as_slice().as_chunks::<12>().0);
    trajectories.iter().try_for_each(|trajectory| {
        assert!(candidates.contains(trajectory), "surplus may only select complete candidate trajectories");
        let mut axes = trajectory
            .as_chunks::<3>()
            .0
            .array_windows()
            .map(|[before, after]| {
                iter::zip(before, after)
                    .map(|(before, after)| (after - before).abs())
                    .enumerate()
                    .filter(|&(_, delta)| delta > 1.0e-12)
                    .exactly_one()
                    .ok()
                    .and_then(|(axis, delta)| ((delta - 2.0 / 3.0).abs() < 1.0e-12).then_some(axis))
            })
            .collect_array::<3>()
            .ok_or(Location::caller())?;
        axes.sort_unstable();
        assert_eq!(axes, [Some(0), Some(1), Some(2)], "one normalized grid jump in each dimension: {trajectory:?}");
        Ok(())
    })
}

#[rstest]
#[case::coarsest(2, None)]
#[case::surplus(6, Some(const { NonZero::new(5).unwrap() }))]
fn morris_recovers_signed_and_absolute_linear_effects_on_normalized_coordinates(#[case] levels: u16, #[case] surplus: Option<NonZero<u16>>) -> Result<(), Failure> {
    let bounds = |start, last| Bounds::try_new(RangeInclusive { start, last });
    let space = nebtm!["independent" => bounds(0.0, 1.0)?, "positive" => bounds(-2.0, 3.0)?, "negative" => bounds(10.0, 12.0)?];
    let design = Morris::new(&space, const { NonZero::new(9).unwrap() }, surplus, Levels::try_new(levels)?, &mut StdRng::seed_from_u64(12));
    let points = &design.points;
    let outputs = DMatrix::from_fn(1, points.ncols(), |_, point| 3.0_f64.mul_add(points[(2, point)], (-2.0_f64).mul_add(points[(1, point)], 11.0)));
    let [result] = design.effects(outputs.as_view())?.try_into().map_err(|_| Location::caller())?;
    let result = result?;
    assert_eq!(result.non_finite, 0);
    [("independent", 0.0_f64), ("positive", 15.0), ("negative", -4.0)].into_iter().try_for_each(|(name, expected)| {
        let effect = result.dimensions.get(&name).ok_or(Location::caller())?;
        assert_eq!((effect.signed.len(), effect.absolute.len()), (9, 9));
        assert_abs_diff_eq!(effect.signed.mean(), expected, epsilon = 1.0e-12);
        assert_abs_diff_eq!(effect.absolute.mean(), expected.abs(), epsilon = 1.0e-12);
        assert_abs_diff_eq!(effect.signed.sample_variance(), 0.0, epsilon = 1.0e-22);
        assert_abs_diff_eq!(effect.absolute.sample_variance(), 0.0, epsilon = 1.0e-22);
        Ok(())
    })
}

// --- [SALTELLI]

#[test]
fn saltelli_recovers_analytical_ishigami_sobol_indices() -> Result<(), Failure> {
    let domain = Bounds::try_new(RangeInclusive { start: -PI, last: PI })?;
    let space = nebtm!["x1" => domain, "x2" => domain, "x3" => domain];
    let design = Saltelli::new(&space, Window::try_new(RangeInclusive { start: 0, last: 16_383 })?, 2024);
    let points = &design.points;
    let outputs = DMatrix::from_fn(1, points.ncols(), |_, point| {
        let first = points[(0, point)].sin();
        7.0_f64.mul_add(points[(1, point)].sin().powi(2), 0.1_f64.mul_add(points[(2, point)].powi(4), 1.0) * first)
    });
    let [result] = design.indices(outputs.as_view())?.try_into().map_err(|_| Location::caller())?;
    let result = result?;
    assert_eq!(result.non_finite, 0);
    assert_eq!(result.dimensions.len().get(), 3);
    let variance = 0.5 + 49.0 / 8.0 + PI.powi(4) / 50.0 + PI.powi(8) / 1800.0;
    let interaction = PI.powi(8) * (1.0 / 18.0 - 1.0 / 50.0) / 100.0;
    let first = 0.5 * (1.0 + PI.powi(4) / 50.0).powi(2);
    let second = 49.0 / 8.0;
    let fractions = [("x1", first / variance, (first + interaction) / variance), ("x2", second / variance, second / variance), ("x3", 0.0, interaction / variance)];
    fractions.into_iter().try_for_each(|(name, first_order, total_order)| -> Result<(), Failure> {
        let indices = result.dimensions.get(&name).ok_or(Location::caller())?;
        let empirical_variance = indices.variance.population_variance();
        assert_abs_diff_eq!(empirical_variance, variance, epsilon = 0.15);
        assert_abs_diff_eq!(indices.first.population_covariance() / empirical_variance, first_order, epsilon = 0.03);
        assert_abs_diff_eq!(indices.total.mean() / empirical_variance, total_order, epsilon = 0.03);
        Ok(())
    })
}

#[test]
fn saltelli_rejects_wrong_shape_and_distinguishes_nonfinite_groups_from_zero_variance() -> Result<(), Failure> {
    let domain = Bounds::try_new(RangeInclusive { start: 0.0, last: 1.0 })?;
    let space = nebtm!["active" => domain, "inactive" => domain];
    let design = Saltelli::new(&space, Window::try_new(RangeInclusive { start: 0, last: 7 })?, 17);
    let points = &design.points;
    assert_matches!(design.indices(DMatrix::zeros(1, 31).as_view()), Err(StatsError::Shape { expected: 32, found: 31 }));
    let outputs = DMatrix::from_fn(3, 32, |row, point| match row {
        0 => 7.0,
        1 => f64::NAN,
        _ if point == 5 => f64::INFINITY,
        _ => points[(0, point)],
    });
    let [constant, non_finite, retained] = design.indices(outputs.as_view())?.try_into().map_err(|_| Location::caller())?;
    assert_matches!(constant, Err(StatsError::Zero(Moment::Variance)));
    assert_matches!(non_finite, Err(StatsError::Degenerate { found: 8, sample: Sample::Groups }));
    let retained = retained?;
    let active = retained.dimensions.get(&"active").ok_or(Location::caller())?;
    let inactive = retained.dimensions.get(&"inactive").ok_or(Location::caller())?;
    assert_eq!((retained.non_finite, active.total.len(), inactive.first.len(), active.variance.len()), (1, 7, 7, 14));
    assert_abs_diff_eq!(inactive.first.population_covariance(), 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(inactive.total.mean(), 0.0, epsilon = 1.0e-12);
    assert!(active.total.mean() > 0.0, "active dimension changes the response");
    Ok(())
}
