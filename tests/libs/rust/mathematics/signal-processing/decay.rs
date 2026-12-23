use core::range::{Range, RangeInclusive};
use core::time::Duration;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use rasm_signal_processing::SpectraError;
use rasm_signal_processing::decay::{Decay, Lundeby};
use rstest::rstest;
use uom::si::f64::Time;
use uom::si::ratio::ratio;
use uom::si::time::second;

use crate::fixtures::{close, series};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [DECAY_CURVES]

#[rstest]
fn invalid_lundeby_options_are_refused(
    #[values(Lundeby { interval: Time::new::<second>(0.0), .. }, Lundeby { range: -1.0, .. }, Lundeby { drop: f64::INFINITY, .. })] options: Lundeby,
) -> Result<(), SpectraError> {
    let input = series(1000.0, [2.0, 1.0, 0.25])?;
    assert_matches!(Decay::new(&input, Some(options)), Err(SpectraError::Lundeby { lundeby }) if lundeby == options);
    Ok(())
}

#[test]
fn noisy_decay_lundeby_detects_floor_and_preserves_exponential_slope() -> Result<(), SpectraError> {
    let fs = 8000.0;
    let tau = 0.12;
    let noise = 0.0007_f64;
    let input = series(fs, iter::zip(0..24_000, [1.0, -1.0].into_iter().cycle()).map(|(index, sign)| noise.mul_add(sign, (-f64::from(index) / (fs * tau)).exp())))?;
    let decay = Decay::new(&input, Some(Lundeby { .. }))?;
    let estimated_noise = decay.noise.ok_or(SpectraError::Truncation { iteration: 0 })?.get::<ratio>();
    assert_abs_diff_eq!(estimated_noise, (noise / (1.0 + noise)).powi(2), epsilon = 3.0e-8);
    let curve = &decay.curve;
    let crossing = -tau * noise.ln();
    assert_abs_diff_eq!(curve.series.samples.len() as f64 / fs, crossing, epsilon = 0.07);
    let fitted = decay.reverberation(RangeInclusive { start: -5.0, last: -25.0 }).ok_or(SpectraError::Truncation { iteration: 0 })?;
    assert_abs_diff_eq!(fitted.time.get::<second>(), 3.0 * 10.0_f64.ln() * tau, epsilon = 0.006);
    Ok(())
}

#[test]
fn schroeder_curve_discards_preonset_and_trailing_zero_padding() -> Result<(), SpectraError> {
    let decay = Decay::new(&series(1000.0, [0.0, 0.05, 2.0, -1.0, 0.0, 1.0, 0.0, 0.0])?, None)?;
    let early = Time::new::<second>(0.001);
    assert_abs_diff_eq!(decay.curve.lag.get::<second>(), 0.002);
    close(decay.curve.series.samples.iter().copied(), [1.0, 1.0 / 3.0, 1.0 / 6.0, 1.0 / 6.0], 1.0e-12);
    assert_eq!(decay.noise, None, "no noise model without Lundeby");
    assert_abs_diff_eq!(decay.centre().get::<second>(), 4.0 / 6000.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(decay.definition(early)?.get::<ratio>(), 2.0 / 3.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(decay.clarity(early)?, 10.0 * 2.0_f64.log10(), epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn silent_and_no_decay_above_noise_are_distinct_refusals() -> Result<(), SpectraError> {
    assert_matches!(Decay::new(&series(1000.0, [0.0; 4])?, None), Err(SpectraError::Silent));
    assert_matches!(Decay::new(&series(1000.0, iter::repeat_n(1.0, 2000))?, Some(Lundeby { .. })), Err(SpectraError::Truncation { iteration: 0 }));
    Ok(())
}

// --- [ACOUSTIC_METRICS]

#[test]
fn exponential_impulse_has_iso_3382_reverberation_and_integral_metrics() -> Result<(), SpectraError> {
    let tau = 0.06;
    let fs = 16_000.0;
    let input = series(fs, (0..32_000).map(|index| (-f64::from(index) / (fs * tau)).exp()))?;
    let decay = Decay::new(&input, None)?;
    let fit = decay.reverberation(RangeInclusive { start: -5.0, last: -35.0 }).ok_or(SpectraError::Truncation { iteration: 0 })?;
    assert_abs_diff_eq!(fit.time.get::<second>(), 3.0 * 10.0_f64.ln() * tau, epsilon = 1.0e-10);
    assert_abs_diff_eq!(fit.nonlinearity.get::<ratio>(), 0.0, epsilon = 1.0e-10);
    let early = Time::new::<second>(0.08);
    assert_abs_diff_eq!(decay.clarity(early)?, 10.0 * (0.16 / tau).exp_m1().log10(), epsilon = 1.0e-10);
    assert_abs_diff_eq!(decay.definition(Time::new::<second>(0.05))?.get::<ratio>(), 1.0 - (-0.10 / tau).exp(), epsilon = 1.0e-10);
    let attenuation = -2.0 / (tau * fs);
    let total_energy = -attenuation.exp_m1().recip();
    assert_abs_diff_eq!(decay.centre().get::<second>(), total_energy * attenuation.exp() / fs, epsilon = 1.0e-10);
    let free = series(fs, [2.0])?;
    assert_abs_diff_eq!(decay.strength(&free)?, 10.0 * (total_energy / 4.0).log10(), epsilon = 1.0e-10);
    let figure = decay.lateral(&input, &free, Range { start: Time::new::<second>(0.005), end: early })?;
    let [first_five, eighty] = [0.005, 0.08].map(|time| (-2.0 * time / tau).exp());
    let fraction = (first_five - eighty) / (1.0 - eighty);
    close([figure.fraction, figure.cosine].map(|value| value.get::<ratio>()), [fraction; 2], 1.0e-10);
    assert_abs_diff_eq!(figure.level, 10.0 * (eighty * total_energy / 4.0).log10(), epsilon = 1.0e-10);
    let window = Range { start: Time::new::<second>(0.0), end: early };
    assert_abs_diff_eq!(decay.interaural(&input, &input, window, Duration::from_millis(1))?.get::<ratio>(), 1.0, epsilon = 1.0e-11);
    Ok(())
}

#[test]
fn insufficient_decay_range_returns_no_reverberation_estimate() -> Result<(), SpectraError> {
    let decay = Decay::new(&series(1000.0, [1.0, 0.9, 0.8])?, None)?;
    assert_eq!(decay.reverberation(RangeInclusive { start: -5.0, last: -25.0 }), None);
    Ok(())
}

#[rstest]
#[case::no_early(0.0, 0.0)]
#[case::no_late(1.0, 1.0)]
fn clarity_requires_energy_on_both_sides_but_definition_accepts_endpoints(#[case] early: f64, #[case] expected: f64) -> Result<(), SpectraError> {
    let input = series(1000.0, [1.0, 0.0, 0.5])?;
    let decay = Decay::new(&input, None)?;
    let early = Time::new::<second>(early);
    assert_matches!(decay.clarity(early), Err(SpectraError::Split { early: reported }) if reported == early);
    assert_abs_diff_eq!(decay.definition(early)?.get::<ratio>(), expected);
    Ok(())
}

#[rstest]
fn negative_or_nonfinite_early_time_is_refused_before_sample_rounding(#[values(-0.0001, f64::NAN)] early: f64) -> Result<(), SpectraError> {
    let decay = Decay::new(&series(1000.0, [1.0, 0.5, 0.25])?, None)?;
    assert_matches!(decay.definition(Time::new::<second>(early)), Err(SpectraError::Split { early: rejected }) if rejected.value.to_bits() == early.to_bits());
    Ok(())
}

#[rstest]
#[case::excludes_outside_energy(1000.0, 0.002, &[1.0, 0.5, 0.25, 0.0], &[0.0, 1.0, 0.0, 0.0], &[0.0, 0.1, 10.0, 0.0])]
#[case::recovers_submillisecond_delay(2000.0, 0.003, &[1.0], &[0.0, 1.0, 0.0, -0.5, 0.0, 0.0], &[0.0, 0.0, 2.0, 0.0, -1.0, 0.0])]
fn interaural_correlates_in_window_and_within_lag(#[case] rate: f64, #[case] end: f64, #[case] impulse: &[f64], #[case] left: &[f64], #[case] right: &[f64]) -> Result<(), SpectraError> {
    let [impulse, left, right] = [impulse, left, right].try_map(|samples| series(rate, samples.iter().copied()))?;
    let decay = Decay::new(&impulse, None)?;
    let window = Range { start: Time::new::<second>(0.0), end: Time::new::<second>(end) };
    assert_abs_diff_eq!(decay.interaural(&left, &right, window, Duration::from_millis(1))?.get::<ratio>(), 1.0, epsilon = 1.0e-12);
    Ok(())
}
