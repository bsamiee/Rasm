use core::num::NonZero;
use core::{array, assert_matches};

use approx::assert_abs_diff_eq;
use average::Variance;
use nonempty_collections::NESlice;
use rand::SeedableRng as _;
use rand::rngs::StdRng;
use rasm_stats::errors::Sample;
use rasm_stats::inference::{Interval, bootstrap, interval};
use rasm_stats::{OpenUnitInterval, OpenUnitIntervalError, StatsError};
use rstest::rstest;

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn mean(draws: &mut [f64]) -> f64 { draws.iter().sum::<f64>() / draws.len() as f64 }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CONFIDENCE]

#[rstest]
#[case::zero(0.0, OpenUnitIntervalError::GreaterViolated)]
#[case::one(1.0, OpenUnitIntervalError::LessViolated)]
#[case::nan(f64::NAN, OpenUnitIntervalError::FiniteViolated)]
#[case::positive_infinity(f64::INFINITY, OpenUnitIntervalError::FiniteViolated)]
fn confidence_excludes_the_closed_boundary(#[case] value: f64, #[case] expected: OpenUnitIntervalError) {
    assert_matches!(OpenUnitInterval::try_new(value), Err(error) if error == expected, "confidence {value}");
}

// --- [STUDENT_INTERVALS]

#[rstest]
#[case::empty(&[])]
#[case::single(&[9.0])]
fn student_interval_refuses_insufficient_observations(#[case] observations: &[f64]) {
    let moments = observations.iter().copied().collect::<Variance>();
    assert_matches!(interval(&moments, const { OpenUnitInterval::try_new(0.95).ok().unwrap() }), Err(StatsError::Observations { found, .. }) if found == moments.len());
}

#[rstest]
#[case::ninety_five(0.95, 2.776_445_105_197_8)]
#[case::ninety_nine(0.99, 4.604_094_871_415_9)]
fn student_interval_uses_tabulated_four_degree_of_freedom_critical_values(#[case] confidence: f64, #[case] critical: f64) -> Result<(), Failure> {
    let moments = [2.0, 4.0, 6.0, 8.0, 10.0].into_iter().collect::<Variance>();
    let actual = interval(&moments, OpenUnitInterval::try_new(confidence)?)?;
    assert_abs_diff_eq!(actual.start, critical.mul_add(-(2.0_f64.sqrt()), 6.0), epsilon = 1.0e-8);
    assert_abs_diff_eq!(actual.last, critical.mul_add(2.0_f64.sqrt(), 6.0), epsilon = 1.0e-8);
    Ok(())
}

// --- [BOOTSTRAP]

#[test]
fn a_constant_sample_has_no_bca_interval_width() -> Result<(), Failure> {
    let actual = bootstrap(
        &const { NESlice::try_from_slice(&[7.0; 4]).unwrap() },
        mean,
        NonZero::<usize>::MIN,
        const { NonZero::new(128).unwrap() },
        Interval::Bca,
        const { OpenUnitInterval::try_new(0.95).ok().unwrap() },
        &mut StdRng::seed_from_u64(2024),
    )?;
    assert_abs_diff_eq!(actual.start, 7.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(actual.last, 7.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn bca_rejects_bias_when_every_resample_falls_on_one_side() -> Result<(), Failure> {
    let sample = array::from_fn::<_, 24, _>(|index| index);
    let result = bootstrap(
        &NESlice::try_from_slice(&sample).ok_or(core::panic::Location::caller())?,
        |draws| {
            draws.sort_unstable();
            draws.chunk_by(|left, right| left == right).count() as f64
        },
        NonZero::<usize>::MIN,
        const { NonZero::new(16).unwrap() },
        Interval::Bca,
        const { OpenUnitInterval::try_new(0.95).ok().unwrap() },
        &mut StdRng::seed_from_u64(8),
    );
    assert_matches!(result, Err(StatsError::Degenerate { found: 16, sample: Sample::Bias }));
    Ok(())
}

#[test]
fn bca_rejects_confidence_interval_crossing_the_adjustment_pole() -> Result<(), Failure> {
    const SAMPLE: [f64; 32] = {
        let mut values = [0.0; 32];
        values[31] = 32.0;
        values
    };
    let estimate = |confidence| {
        bootstrap(&const { NESlice::try_from_slice(&SAMPLE).unwrap() }, mean, NonZero::<usize>::MIN, const { NonZero::new(4096).unwrap() }, Interval::Bca, confidence, &mut StdRng::seed_from_u64(4))
    };
    let ordinary = estimate(const { OpenUnitInterval::try_new(0.9).ok().unwrap() })?;
    let extreme = estimate(const { OpenUnitInterval::try_new(1.0 - f64::EPSILON).ok().unwrap() });
    assert!(ordinary.start < ordinary.last, "a nonsingular 90% interval has positive width");
    assert_matches!(extreme, Err(StatsError::Degenerate { found: 4096, sample: Sample::Adjustment }));
    Ok(())
}

#[test]
fn bootstrap_refuses_nonfinite_statistic_estimates() {
    let result = bootstrap(
        &const { NESlice::try_from_slice(&[3, 8, 10]).unwrap() },
        |_| f64::INFINITY,
        NonZero::<usize>::MIN,
        const { NonZero::new(12).unwrap() },
        Interval::Percentile,
        const { OpenUnitInterval::try_new(0.9).ok().unwrap() },
        &mut StdRng::seed_from_u64(22),
    );
    assert_matches!(result, Err(StatsError::Degenerate { found: 12, sample: Sample::Resamples }));
}

#[rstest]
#[case::percentile(Interval::Percentile, 2.0)]
#[case::bias_corrected(Interval::Bca, 3.0)]
fn bootstrap_skewed_mean_matches_the_exact_binomial_quantiles(#[case] method: Interval, #[case] upper: f64) -> Result<(), Failure> {
    let confidence = const { OpenUnitInterval::try_new(0.86).ok().unwrap() };
    let actual = bootstrap(
        &const { NESlice::try_from_slice(&[0.0, 0.0, 0.0, 4.0]).unwrap() },
        |draws| draws.iter().sum::<f64>() / 4.0,
        NonZero::<usize>::MIN,
        const { NonZero::new(32_768).unwrap() },
        method,
        confidence,
        &mut StdRng::seed_from_u64(2024),
    )?;
    assert_abs_diff_eq!(actual.start, 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(actual.last, upper, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn circular_block_bootstrap_preserves_within_block_successors() -> Result<(), Failure> {
    let actual = bootstrap(
        &const { NESlice::try_from_slice(&[1, 2, 4, 8]).unwrap() },
        |draws| draws.as_chunks::<2>().0.iter().filter(|chunk| matches!(chunk, [1, 2] | [2, 4] | [4, 8] | [8, 1])).count() as f64,
        const { NonZero::new(2).unwrap() },
        const { NonZero::new(256).unwrap() },
        Interval::Percentile,
        const { OpenUnitInterval::try_new(1.0 - f64::EPSILON).ok().unwrap() },
        &mut StdRng::seed_from_u64(87),
    )?;
    assert_abs_diff_eq!(actual.start, 2.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(actual.last, 2.0, epsilon = 1.0e-12);
    Ok(())
}
