use core::assert_matches;
use core::ops::ControlFlow;
use core::panic::Location;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use nalgebra::{DMatrix, DMatrixView, matrix};
use nonempty_collections::{NEBTreeMap, nebtm};
use nuts_rs::DiagNutsSettings;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_stats::calibration::{Convergence, Fit, Trace, calibrate, convergence, fit};
use rasm_stats::errors::{Moment, Sample};
use rasm_stats::{Bounds, BoundsError, StatsError};
use rstest::rstest;
use typed_floats::as_const;

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn diagnostic(traces: &[Trace]) -> Result<Convergence, Failure> { convergence(&space()?, traces)?.get(&"x").copied().ok_or(Failure::Missing(Location::caller())) }

// --- [FIXTURES] ------------------------------------------------------------------------

fn space() -> Result<NEBTreeMap<&'static str, Bounds>, BoundsError> { Ok(NEBTreeMap::new("x", Bounds::try_new(RangeInclusive { start: -200.0, last: 200.0 })?)) }

fn trace(draws: DMatrix<f64>) -> Trace { Trace { draws, progress: Vec::new() } }

fn simulated_chains(shift: f64) -> [Trace; 4] {
    let mut rng = ChaCha8Rng::seed_from_u64(147);
    core::array::from_fn(|chain| trace(DMatrix::from_fn(1, 1000, |_, _| (chain as f64).mul_add(shift, rng.random_range(-1.0..1.0)))))
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [FIT]

#[rstest]
#[case::nonfinite_input(&[(f64::NAN, 90.0)])]
#[case::overflowed_residual_and_square(&[(1.0e308, -1.0e308), (100.0, -1.0e200)])]
fn ashrae_fit_uses_finite_residual_degrees_of_freedom_and_measured_mean(#[case] omitted: &[(f64, f64)]) -> Result<(), Failure> {
    let found = fit(core::iter::chain([(100.0, 90.0), (120.0, 125.0), (80.0, 65.0)], omitted.iter().copied()), 1)?;
    assert_eq!(found.non_finite, omitted.len().strict_cast::<u64>(), "excluded pairs {omitted:?}");
    assert_abs_diff_eq!(found.nmbe, 0.1, epsilon = 1.0e-14);
    assert_abs_diff_eq!(found.cv_rmse, 175.0_f64.sqrt() / 100.0, epsilon = 1.0e-14);
    Ok(())
}

#[rstest]
#[case::positive_edge(0.05, 0.15, true)]
#[case::negative_edge(-0.05, 0.15, true)]
#[case::bias_above(0.050_001, 0.15, false)]
#[case::bias_below(-0.050_001, 0.15, false)]
#[case::scatter_above(0.0, 0.150_001, false)]
fn ashrae_monthly_thresholds_are_inclusive_and_two_sided(#[case] nmbe: f64, #[case] cv_rmse: f64, #[case] expected: bool) {
    assert_eq!((Fit { nmbe, cv_rmse, non_finite: 0 }).within(as_const!(StrictlyPositiveFinite, 0.05), as_const!(StrictlyPositiveFinite, 0.15)), expected, "NMBE {nmbe}, CV(RMSE) {cv_rmse}");
}

#[test]
fn finite_squares_stay_finite_when_scaled_by_residual_degrees_of_freedom() -> Result<(), Failure> {
    let found = fit([(1.0e154, 0.0), (1.0e154, 0.0)], 1)?;
    assert_eq!(found.non_finite, 0);
    assert_abs_diff_eq!(found.nmbe, 2.0, epsilon = 1.0e-14);
    assert_abs_diff_eq!(found.cv_rmse, 2.0_f64.sqrt(), epsilon = 1.0e-14);
    Ok(())
}

#[test]
fn fit_refuses_zero_dof_and_zero_reference_mean() {
    assert_matches!(fit([(1.0, 0.0), (f64::INFINITY, 1.0)], 1), Err(StatsError::Pairs { found: 1, parameters: 1 }));
    assert_matches!(fit([(1.0, 0.0), (-1.0, 0.0)], 0), Err(StatsError::Zero(Moment::Mean)));
}

// --- [POSTERIOR_CHAINS]

#[test]
fn bounded_nuts_recovers_truncated_gaussian_moments() -> Result<(), Failure> {
    let domain = nebtm!["x" => Bounds::try_new(RangeInclusive { start: -1.0, last: 1.0 })?, "y" => Bounds::try_new(RangeInclusive { start: 1.0, last: 5.0 })?];
    let settings = DiagNutsSettings { num_tune: 600, num_draws: 1500, num_chains: 4, seed: 890, ..Default::default() };
    let starts = matrix![-0.7, -0.2, 0.4, 0.8; 1.5, 2.4, 3.6, 4.7];
    let density = |value: &[f64], gradient: &mut [f64]| {
        gradient.copy_from_slice(&[-value[0], -(value[1] - 3.0) / 4.0]);
        -0.5 * value[0].mul_add(value[0], ((value[1] - 3.0) / 2.0).powi(2))
    };

    let run = |positions: DMatrixView<'_, f64>| calibrate(&domain, &settings, positions, density, |_| ControlFlow::Continue(()));
    let traces = run(starts.as_view())?;

    let diagnostics = convergence(&domain, &traces)?;
    let count = traces.iter().map(|trace| trace.draws.ncols()).sum::<usize>() as f64;
    [("x", 0.0, 1.0), ("y", 3.0, 2.0)].into_iter().enumerate().try_for_each(|(row, (key, mean, sigma))| -> Result<(), Failure> {
        let values = || traces.iter().flat_map(|trace| trace.draws.row(row).into_iter().copied());
        let observed = values().sum::<f64>() / count;
        let variance = values().map(|value| (value - observed).powi(2)).sum::<f64>() / count;
        let expected = 0.291_125_094_772_793 * sigma * sigma;
        let estimate = diagnostics.get(&key).ok_or(Location::caller())?;
        assert!(estimate.rhat < 1.03 && estimate.ess_bulk > 700.0, "{key}: Rhat {}, ESS {}", estimate.rhat, estimate.ess_bulk);
        assert_abs_diff_eq!(observed, mean, epsilon = 4.0 * (expected / estimate.ess_bulk).sqrt());
        assert_abs_diff_eq!(variance, expected, epsilon = expected * 0.08);
        assert!(values().all(|value| mean - sigma < value && value < mean + sigma), "{key} leaves open bounds");
        Ok(())
    })?;

    let mut bad = starts;
    bad[(0, 0)] = -1.0;
    let rejected = run(bad.as_view());
    assert_matches!(rejected, Err(errors) if errors.len().get() == 1 && matches!(errors.first(), StatsError::Start { chain: 0, dimension: 0 }));
    Ok(())
}

#[test]
fn chains_with_disjoint_support_fail_mixing_diagnostics() -> Result<(), Failure> {
    let found = diagnostic(&simulated_chains(8.0))?;
    assert!(found.rhat > 1.5 && found.ess_bulk < 30.0 && found.ess_tail < 100.0, "disjoint supports do not mix: Rhat {}, bulk ESS {}, tail ESS {}", found.rhat, found.ess_bulk, found.ess_tail);
    Ok(())
}

#[rstest]
#[case::same(2.0)]
#[case::different(3.0)]
fn immobile_chains_have_infinite_rhat_and_zero_effective_samples(#[case] second: f64) -> Result<(), Failure> {
    let found = diagnostic(&[2.0, second].map(|value| trace(DMatrix::from_element(1, 64, value))))?;
    assert_eq!((found.rhat, found.ess_bulk, found.ess_tail), (f64::INFINITY, 0.0, 0.0), "immobile chains have no effective exploration even if they agree");
    Ok(())
}

#[test]
fn independent_draws_have_near_nominal_bulk_and_tail_effective_sample_size() -> Result<(), Failure> {
    let found = diagnostic(&simulated_chains(0.0))?;
    assert_abs_diff_eq!(found.rhat, 1.0, epsilon = 0.02);
    assert!((2800.0..=6000.0).contains(&found.ess_bulk), "independent 4000 draws: bulk ESS {}", found.ess_bulk);
    assert!((2800.0..=6000.0).contains(&found.ess_tail), "independent 4000 draws: tail ESS {}", found.ess_tail);
    Ok(())
}

#[test]
fn split_diagnostics_refuse_short_and_nonfinite_traces() -> Result<(), Failure> {
    let domain = space()?;
    let diagnose = |draws| convergence(&domain, &[trace(draws)]);
    assert_matches!(diagnose(DMatrix::from_row_slice(1, 3, &[1.0, 2.0, 3.0])), Err(StatsError::Degenerate { found: 3, sample: Sample::Draws }));
    assert_matches!(diagnose(DMatrix::from_row_slice(1, 4, &[1.0, 2.0, f64::NAN, 4.0])), Err(StatsError::Draw { trace: 0, dimension: 0, draw: 2 }));
    assert_matches!(diagnose(DMatrix::zeros(2, 4)), Err(StatsError::Shape { expected: 1, found: 2 }));
    Ok(())
}

#[test]
fn split_rank_ess_matches_direct_autocovariance_on_a_drifting_trace() -> Result<(), Failure> {
    let found = diagnostic(&[0.0, 0.5].map(|offset| trace(DMatrix::from_fn(1, 128, |_, draw| draw as f64 + offset))))?;
    assert_abs_diff_eq!(found.rhat, 1.823_587_321_430_647_5, epsilon = 1.0e-10);
    assert_abs_diff_eq!(found.ess_bulk, 2.910_060_569_415_549_5, epsilon = 1.0e-10);
    Ok(())
}
