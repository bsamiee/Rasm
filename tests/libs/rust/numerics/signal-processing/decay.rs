use core::range::{Range, RangeInclusive};
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use rasm_signal_processing::{Decay, Lagged, Lundeby, SpectraError, centre, clarity, definition, interaural, lateral, reverberation, strength};
use rstest::rstest;
use uom::si::f64::{Ratio, Time};
use uom::si::ratio::ratio;
use uom::si::time::second;

use crate::{close, series};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn exponential_impulse_has_iso_3382_reverberation_and_integral_metrics() -> Result<(), SpectraError> {
    let tau = 0.06;
    let fs = 16_000.0;
    let input = series(fs, (0..32_000).map(|index| (-f64::from(index) / (fs * tau)).exp()))?;
    let decay = Decay::new(&input, None)?;
    let fit = reverberation(&decay, RangeInclusive { start: -5.0, last: -35.0 }).ok_or(SpectraError::Truncation { iteration: 0 })?;
    assert_abs_diff_eq!(fit.time.get::<second>(), 3.0 * 10.0_f64.ln() * tau, epsilon = 1.0e-10);
    assert_abs_diff_eq!(fit.nonlinearity.get::<ratio>(), 0.0, epsilon = 1.0e-10);
    let early = Time::new::<second>(0.08);
    assert_abs_diff_eq!(clarity(&decay, early)?, 10.0 * (0.16 / tau).exp_m1().log10(), epsilon = 1.0e-10);
    assert_abs_diff_eq!(definition(&decay, Time::new::<second>(0.05))?.get::<ratio>(), 1.0 - (-0.10 / tau).exp(), epsilon = 1.0e-10);
    assert_abs_diff_eq!(centre(&decay).get::<second>(), 1.0 / (fs * (2.0 / (tau * fs)).exp_m1()), epsilon = 1.0e-10);
    let free = series(fs, [2.0])?;
    assert_abs_diff_eq!(strength(&decay, &free)?, 10.0 * (0.25 / (1.0 - (-2.0 / (tau * fs)).exp())).log10(), epsilon = 1.0e-10);
    let figure = lateral(&decay, &input, &free)?;
    let [first_five, eighty] = [0.005, 0.08].map(|time| (-2.0 * time / tau).exp());
    let fraction = (first_five - eighty) / (1.0 - eighty);
    assert_abs_diff_eq!(figure.fraction.get::<ratio>(), fraction, epsilon = 1.0e-10);
    assert_abs_diff_eq!(figure.cosine.get::<ratio>(), fraction, epsilon = 1.0e-10);
    assert_abs_diff_eq!(figure.level, 10.0 * (eighty / (4.0 * (1.0 - (-2.0 / (tau * fs)).exp()))).log10(), epsilon = 1.0e-10);
    let window = Range { start: Time::new::<second>(0.0), end: early };
    assert_abs_diff_eq!(interaural(&decay, &input, &input, window)?.get::<ratio>(), 1.0, epsilon = 1.0e-11);
    Ok(())
}

#[test]
fn schroeder_curve_discards_preonset_and_trailing_zero_padding() -> Result<(), SpectraError> {
    let input = series(1000.0, [0.0, 0.05, 2.0, -1.0, 0.0, 1.0, 0.0, 0.0])?;
    let decay = Decay::new(&input, None)?;
    let curve: &Lagged = decay.as_ref();
    assert_abs_diff_eq!(curve.lag.get::<second>(), 0.002);
    close(curve.series.samples.iter().copied(), [1.0, 1.0 / 3.0, 1.0 / 6.0, 1.0 / 6.0], 1.0e-12);
    let noise: &Option<Ratio> = decay.as_ref();
    assert_eq!(*noise, None, "no noise model without Lundeby");
    assert_abs_diff_eq!(centre(&decay).get::<second>(), 4.0 / 6000.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(definition(&decay, Time::new::<second>(0.001))?.get::<ratio>(), 2.0 / 3.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(clarity(&decay, Time::new::<second>(0.001))?, 10.0 * 2.0_f64.log10(), epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn noisy_decay_lundeby_detects_floor_and_preserves_exponential_slope() -> Result<(), SpectraError> {
    let fs = 8000.0;
    let tau = 0.12;
    let noise = 0.0007;
    let input = series(fs, (0_u32..24_000).map(|index| f64::mul_add(noise, if index.is_multiple_of(2) { 1.0 } else { -1.0 }, (-f64::from(index) / (fs * tau)).exp())))?;
    let decay = Decay::new(&input, Some(Lundeby { .. }))?;
    let noise_model: &Option<Ratio> = decay.as_ref();
    let estimated_noise = noise_model.ok_or(SpectraError::Truncation { iteration: 0 })?.get::<ratio>();
    assert_abs_diff_eq!(estimated_noise, (noise / (1.0 + noise)).powi(2), epsilon = 3.0e-8);
    let curve: &Lagged = decay.as_ref();
    let crossing = -tau * noise.ln();
    assert_abs_diff_eq!(f64::from(u32::try_from(curve.series.samples.len()).map_err(|_| SpectraError::Empty)?) / fs, crossing, epsilon = 0.07);
    let fitted = reverberation(&decay, RangeInclusive { start: -5.0, last: -25.0 }).ok_or(SpectraError::Truncation { iteration: 0 })?;
    assert_abs_diff_eq!(fitted.time.get::<second>(), 3.0 * 10.0_f64.ln() * tau, epsilon = 0.006);
    Ok(())
}

#[test]
fn silent_and_no_decay_above_noise_are_distinct_refusals() -> Result<(), SpectraError> {
    assert_matches!(Decay::new(&series(1000.0, [0.0; 4])?, None), Err(SpectraError::Silent));
    assert_matches!(Decay::new(&series(1000.0, iter::repeat_n(1.0, 2000))?, Some(Lundeby { .. })), Err(SpectraError::Truncation { iteration: 0 }));
    Ok(())
}

#[rstest]
#[case(Lundeby { interval: Time::new::<second>(0.0), .. })]
#[case(Lundeby { range: -1.0, .. })]
#[case(Lundeby { drop: f64::INFINITY, .. })]
fn invalid_lundeby_options_are_refused(#[case] options: Lundeby) -> Result<(), SpectraError> {
    let input = series(1000.0, [2.0, 1.0, 0.25])?;
    assert_matches!(Decay::new(&input, Some(options)), Err(SpectraError::Lundeby { lundeby }) if lundeby == options);
    Ok(())
}

#[rstest]
#[case::no_early(0.0, 0.0)]
#[case::no_late(1.0, 1.0)]
fn clarity_requires_energy_on_both_sides_but_definition_accepts_endpoints(#[case] early: f64, #[case] expected: f64) -> Result<(), SpectraError> {
    let input = series(1000.0, [1.0, 0.0, 0.5])?;
    let decay = Decay::new(&input, None)?;
    let early = Time::new::<second>(early);
    assert_matches!(clarity(&decay, early), Err(SpectraError::Split { early: reported }) if reported == early);
    assert_abs_diff_eq!(definition(&decay, early)?.get::<ratio>(), expected);
    Ok(())
}

#[rstest]
#[case(-0.0001)]
#[case(f64::NAN)]
fn negative_or_nonfinite_early_time_is_refused_before_sample_rounding(#[case] early: f64) -> Result<(), SpectraError> {
    let decay = Decay::new(&series(1000.0, [1.0, 0.5, 0.25])?, None)?;
    assert_matches!(definition(&decay, Time::new::<second>(early)), Err(SpectraError::Split { early: rejected }) if rejected.value.to_bits() == early.to_bits());
    Ok(())
}

#[test]
fn interaural_window_excludes_outside_energy_even_when_lagged() -> Result<(), SpectraError> {
    let left = series(1000.0, [0.0, 1.0, 0.0, 0.0])?;
    let right = series(1000.0, [0.0, 0.1, 10.0, 0.0])?;
    let decay = Decay::new(&series(1000.0, [1.0, 0.5, 0.25, 0.0])?, None)?;
    let window = Range { start: Time::new::<second>(0.0), end: Time::new::<second>(0.002) };
    assert_abs_diff_eq!(interaural(&decay, &left, &right, window)?.get::<ratio>(), 1.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn interaural_recovers_permitted_submillisecond_delay() -> Result<(), SpectraError> {
    let left = series(2000.0, [0.0, 1.0, 0.0, -0.5, 0.0, 0.0])?;
    let right = series(2000.0, [0.0, 0.0, 2.0, 0.0, -1.0, 0.0])?;
    let decay = Decay::new(&series(2000.0, [1.0])?, None)?;
    let window = Range { start: Time::new::<second>(0.0), end: Time::new::<second>(0.003) };
    assert_abs_diff_eq!(interaural(&decay, &left, &right, window)?.get::<ratio>(), 1.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn insufficient_decay_range_returns_no_reverberation_estimate() -> Result<(), SpectraError> {
    let decay = Decay::new(&series(1000.0, [1.0, 0.9, 0.8])?, None)?;
    assert_eq!(reverberation(&decay, RangeInclusive { start: -5.0, last: -25.0 }), None);
    Ok(())
}
