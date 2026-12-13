use core::assert_matches;
use core::ops::ControlFlow;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use nalgebra::DMatrix;
use nonempty_collections::NEBTreeMap;
use nuts_rs::DiagNutsSettings;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_stats::{Bounds, Fit, Moment, Sample, StatsError, Trace, calibrate, calibrated, convergence, fit};
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn space() -> Result<NEBTreeMap<&'static str, Bounds>, Failure> { Ok(NEBTreeMap::new("x", Bounds::try_new(RangeInclusive { start: -200.0, last: 200.0 })?)) }

#[rstest]
#[case::same(2.0)]
#[case::different(3.0)]
fn immobile_chains_have_infinite_rhat_and_zero_effective_samples(#[case] second: f64) -> Result<(), Failure> {
    let domain = space()?;
    let traces = [2.0, second].map(|value| Trace { draws: DMatrix::from_element(1, 64, value), progress: Vec::new() });
    let diagnostic = convergence(&domain, &traces)?;
    let found = diagnostic.get(&"x").ok_or(Failure::Missing(Missing::DimensionDiagnostic))?;
    assert_eq!((found.rhat, found.ess_bulk, found.ess_tail), (f64::INFINITY, 0.0, 0.0), "immobile chains have no effective exploration even if they agree");
    Ok(())
}

fn simulated_chains(shift: f64) -> Vec<Trace> {
    let mut rng = ChaCha8Rng::seed_from_u64(147);
    (0..4).map(|chain| Trace { draws: DMatrix::from_fn(1, 1000, |_, _| f64::from(chain).mul_add(shift, rng.random_range(-1.0..1.0))), progress: Vec::new() }).collect()
}

#[test]
fn independent_draws_have_near_nominal_bulk_and_tail_effective_sample_size() -> Result<(), Failure> {
    let domain = space()?;
    let diagnostic = convergence(&domain, &simulated_chains(0.0))?;
    let found = diagnostic.get(&"x").ok_or(Failure::Missing(Missing::DimensionDiagnostic))?;
    assert_abs_diff_eq!(found.rhat, 1.0, epsilon = 0.02);
    assert!((2800.0..=6000.0).contains(&found.ess_bulk), "independent 4000 draws: bulk ESS {}", found.ess_bulk);
    assert!((2800.0..=6000.0).contains(&found.ess_tail), "independent 4000 draws: tail ESS {}", found.ess_tail);
    Ok(())
}

#[test]
fn chains_with_disjoint_support_fail_mixing_diagnostics() -> Result<(), Failure> {
    let domain = space()?;
    let diagnostic = convergence(&domain, &simulated_chains(8.0))?;
    let found = diagnostic.get(&"x").ok_or(Failure::Missing(Missing::DimensionDiagnostic))?;
    assert!(found.rhat > 1.5 && found.ess_bulk < 30.0 && found.ess_tail < 100.0, "disjoint supports do not mix: Rhat {}, bulk ESS {}, tail ESS {}", found.rhat, found.ess_bulk, found.ess_tail);
    Ok(())
}

#[test]
fn split_rank_ess_matches_direct_autocovariance_on_a_drifting_trace() -> Result<(), Failure> {
    let domain = space()?;
    let traces = [0.0, 0.5].map(|offset| Trace { draws: DMatrix::from_fn(1, 128, |_, draw| nalgebra::convert::<usize, f64>(draw) + offset), progress: Vec::new() });
    let diagnostic = convergence(&domain, &traces)?;
    let found = diagnostic.get(&"x").ok_or(Failure::Missing(Missing::DimensionDiagnostic))?;
    assert_abs_diff_eq!(found.rhat, 1.823_587_321_430_647_5, epsilon = 1.0e-10);
    assert_abs_diff_eq!(found.ess_bulk, 2.910_060_569_415_549_5, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn split_diagnostics_refuse_short_and_nonfinite_traces() -> Result<(), Failure> {
    let domain = space()?;
    let short = Trace { draws: DMatrix::from_row_slice(1, 3, &[1.0, 2.0, 3.0]), progress: Vec::new() };
    assert_matches!(convergence(&domain, &[short]), Err(StatsError::Degenerate { found: 3, sample: Sample::Draws }));
    let bad = Trace { draws: DMatrix::from_row_slice(1, 4, &[1.0, 2.0, f64::NAN, 4.0]), progress: Vec::new() };
    assert_matches!(convergence(&domain, &[bad]), Err(StatsError::Draw { trace: 0, dimension: 0, draw: 2 }));
    let misaligned = Trace { draws: DMatrix::zeros(2, 4), progress: Vec::new() };
    assert_matches!(convergence(&domain, &[misaligned]), Err(StatsError::Shape { expected: 1, found: 2 }));
    Ok(())
}

#[test]
fn ashrae_fit_uses_degrees_of_freedom_and_measured_mean() -> Result<(), Failure> {
    let found = fit([(100.0, 90.0), (120.0, 125.0), (80.0, 65.0), (f64::NAN, 90.0)], 1)?;
    assert_eq!(found.non_finite, 1);
    assert_abs_diff_eq!(found.nmbe, 0.1, epsilon = 1.0e-14);
    assert_abs_diff_eq!(found.cv_rmse, 175.0_f64.sqrt() / 100.0, epsilon = 1.0e-14);
    Ok(())
}

#[test]
fn overflowed_residuals_cannot_poison_fit_metrics() -> Result<(), Failure> {
    let found = fit([(100.0, 90.0), (120.0, 125.0), (80.0, 65.0), (1.0e308, -1.0e308), (100.0, -1.0e200)], 1)?;
    assert_eq!(found.non_finite, 2, "finite inputs can still produce unrepresentable residuals or squares");
    assert_abs_diff_eq!(found.nmbe, 0.1, epsilon = 1.0e-14);
    assert_abs_diff_eq!(found.cv_rmse, 175.0_f64.sqrt() / 100.0, epsilon = 1.0e-14);
    Ok(())
}

#[test]
fn finite_squares_stay_finite_when_scaled_by_residual_degrees_of_freedom() -> Result<(), Failure> {
    let found = fit([(1.0e154, 0.0), (1.0e154, 0.0)], 1)?;
    assert_eq!(found.non_finite, 0);
    assert_abs_diff_eq!(found.nmbe, 2.0, epsilon = 1.0e-14);
    assert_abs_diff_eq!(found.cv_rmse, 2.0_f64.sqrt(), epsilon = 1.0e-14);
    Ok(())
}

#[rstest]
#[case::positive_edge(0.05, 0.15, true)]
#[case::negative_edge(-0.05, 0.15, true)]
#[case::bias_above(0.050_001, 0.15, false)]
#[case::bias_below(-0.050_001, 0.15, false)]
#[case::scatter_above(0.0, 0.150_001, false)]
fn ashrae_monthly_thresholds_are_inclusive_and_two_sided(#[case] nmbe: f64, #[case] cv_rmse: f64, #[case] expected: bool) -> Result<(), Failure> {
    assert_eq!(calibrated(Fit { nmbe, cv_rmse, non_finite: 0 }, StrictlyPositiveFinite::new(0.05)?, StrictlyPositiveFinite::new(0.15)?), expected);
    Ok(())
}

#[test]
fn fit_refuses_zero_dof_and_zero_reference_mean() {
    assert_matches!(fit([(1.0, 0.0), (f64::INFINITY, 1.0)], 1), Err(StatsError::Pairs { found: 1, parameters: 1 }));
    assert_matches!(fit([(1.0, 0.0), (-1.0, 0.0)], 0), Err(StatsError::Zero(Moment::Mean)));
}

#[test]
fn bounded_nuts_recovers_truncated_gaussian_moments() -> Result<(), Failure> {
    let mut domain = NEBTreeMap::new("x", Bounds::try_new(RangeInclusive { start: -1.0, last: 1.0 })?);
    domain.insert("y", Bounds::try_new(RangeInclusive { start: 1.0, last: 5.0 })?);
    let settings = DiagNutsSettings { num_tune: 600, num_draws: 1500, num_chains: 4, seed: 890, ..Default::default() };
    let starts = DMatrix::from_row_slice(2, 4, &[-0.7, -0.2, 0.4, 0.8, 1.5, 2.4, 3.6, 4.7]);
    let density = |value: &[f64], gradient: &mut [f64]| {
        gradient.copy_from_slice(&[-value[0], -(value[1] - 3.0) / 4.0]);
        -0.5 * value[0].mul_add(value[0], ((value[1] - 3.0) / 2.0).powi(2))
    };
    let traces = calibrate(&domain, &settings, starts.as_view(), density, |_| ControlFlow::Continue(()))?;
    let diagnostics = convergence(&domain, &traces)?;
    for (row, (key, mean, sigma)) in [("x", 0.0, 1.0), ("y", 3.0, 2.0)].into_iter().enumerate() {
        let values = traces.iter().flat_map(|trace| trace.draws.row(row).into_iter().copied()).collect::<Vec<_>>();
        let count = nalgebra::convert::<usize, f64>(values.len());
        let observed = values.iter().sum::<f64>() / count;
        let variance = values.iter().map(|value| (value - observed).powi(2)).sum::<f64>() / count;
        let expected = 0.291_125_094_772_793 * sigma * sigma;
        let estimate = diagnostics.get(&key).ok_or(Failure::Missing(Missing::DimensionDiagnostic))?;
        assert!(estimate.rhat < 1.03 && estimate.ess_bulk > 700.0, "{key}: Rhat {}, ESS {}", estimate.rhat, estimate.ess_bulk);
        assert_abs_diff_eq!(observed, mean, epsilon = 4.0 * (expected / estimate.ess_bulk).sqrt());
        assert_abs_diff_eq!(variance, expected, epsilon = expected * 0.08);
        assert!(values.iter().all(|&value| mean - sigma < value && value < mean + sigma), "{key} leaves open bounds");
    }
    let bad = DMatrix::from_row_slice(2, 4, &[-1.0, -0.2, 0.4, 0.8, 1.5, 2.4, 3.6, 4.7]);
    let rejected = calibrate(&domain, &settings, bad.as_view(), density, |_| ControlFlow::Continue(()));
    assert_matches!(rejected, Err(errors) if errors.len().get() == 1 && errors.iter().any(|error| matches!(error, StatsError::Start { chain: 0, dimension: 0 })));
    Ok(())
}
