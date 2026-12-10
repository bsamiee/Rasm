use core::f64::consts::{PI, TAU};
use core::mem::discriminant;
use core::num::NonZero;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use biquad::{Errors, Type};
use nalgebra::convert;
use rasm_signal_processing::{Direction, Pass, SpectraError, Stage, Weighting, bands, bank, filter, response};
use rstest::rstest;
use uom::si::f64::Frequency;
use uom::si::frequency::hertz;

use crate::{band, close, rate, series};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case(Pass::Low(Frequency::new::<hertz>(1000.0)), &[1000.0])]
#[case(Pass::High(Frequency::new::<hertz>(1000.0)), &[1000.0])]
#[case(Pass::Band(band(1000.0, 3000.0)?), &[1000.0, 3000.0])]
#[case(Pass::Stop(band(1000.0, 3000.0)?), &[1000.0, 3000.0])]
fn butterworth_is_half_power_at_each_cutoff(#[case] pass: Pass, #[case] cutoffs: &[f64], #[values(1, 2, 3, 4)] order: u8) -> Result<(), SpectraError> {
    let stages = [Stage::Butterworth { pass, order: NonZero::new(order).ok_or(SpectraError::Empty)? }];
    let frequencies = cutoffs.iter().copied().map(Frequency::new::<hertz>).collect::<Vec<_>>();
    let actual = response(rate(16_000.0)?, &frequencies, stages, Direction::Forward)?;
    close(actual.iter().map(num_complex::Complex::norm_sqr), iter::repeat_n(0.5, cutoffs.len()), 1.0e-11);
    let zero = response(rate(16_000.0)?, frequencies, stages, Direction::ZeroPhase)?;
    close(zero.iter().map(|gain| gain.re), iter::repeat_n(0.5, cutoffs.len()), 1.0e-11);
    close(zero.iter().map(|gain| gain.im), iter::repeat_n(0.0, cutoffs.len()), 1.0e-12);
    Ok(())
}

#[rstest]
#[case::low(Pass::Low(Frequency::new::<hertz>(1000.0)), 1.0, 0.0)]
#[case::high(Pass::High(Frequency::new::<hertz>(1000.0)), 0.0, 1.0)]
#[case::band(Pass::Band(band(1000.0, 3000.0)?), 0.0, 0.0)]
#[case::stop(Pass::Stop(band(1000.0, 3000.0)?), 1.0, 1.0)]
fn butterworth_dc_and_nyquist_limits_follow_pass_type(#[case] pass: Pass, #[case] dc: f64, #[case] nyquist: f64) -> Result<(), SpectraError> {
    let actual = response(rate(16_000.0)?, [0.0, 8000.0].map(Frequency::new::<hertz>), [Stage::Butterworth { pass, order: const { NonZero::new(5).unwrap() } }], Direction::Forward)?;
    close(actual.iter().map(|gain| gain.norm()), [dc, nyquist], 1.0e-11);
    Ok(())
}

#[test]
fn zero_phase_impulse_is_symmetric_and_has_squared_butterworth_response() -> Result<(), SpectraError> {
    let length = 2049;
    let midpoint = length / 2;
    let input = series(8000.0, (0..length).map(|index| if index == midpoint { 1.0 } else { 0.0 }))?;
    let stage = Stage::Butterworth { pass: Pass::Low(Frequency::new::<hertz>(1000.0)), order: const { NonZero::new(4).unwrap() } };
    let forward = filter(&input, [stage], Direction::Forward)?;
    let reverse = filter(&input, [stage], Direction::Reverse)?;
    close(reverse.samples.iter().copied(), forward.samples.iter().rev().copied(), 1.0e-11);
    let zero = filter(&input, [stage], Direction::ZeroPhase)?;
    close(zero.samples.iter().copied(), zero.samples.iter().rev().copied(), 1.0e-11);
    assert_abs_diff_eq!(zero.samples.sum(), 1.0, epsilon = 1.0e-11);
    let expected_gain = |frequency: f64| 1.0 / (1.0 + ((PI * frequency / 8000.0).tan() / (PI / 8.0).tan()).powi(8));
    for frequency in [250.0, 500.0, 1000.0, 1700.0, 2500.0] {
        let omega = TAU * frequency / 8000.0;
        let gain: f64 = zero.samples.iter().enumerate().map(|(index, value)| value * (omega * (convert::<usize, f64>(index) - convert::<usize, f64>(midpoint))).cos()).sum();
        assert_abs_diff_eq!(gain, expected_gain(frequency), epsilon = 1.0e-11);
    }
    Ok(())
}

#[rstest]
#[case::singleton(1)]
#[case::short(5)]
fn zero_phase_initialization_preserves_constant_for_lowpass_and_rejects_dc_for_highpass(#[case] length: usize) -> Result<(), SpectraError> {
    let input = series(48_000.0, iter::repeat_n(-2.75, length))?;
    let order = const { NonZero::new(6).unwrap() };
    let low = filter(&input, [Stage::Butterworth { pass: Pass::Low(Frequency::new::<hertz>(200.0)), order }], Direction::ZeroPhase)?;
    let high = filter(&input, [Stage::Butterworth { pass: Pass::High(Frequency::new::<hertz>(200.0)), order }], Direction::ZeroPhase)?;
    close(low.samples.iter().copied(), iter::repeat_n(-2.75, length), 1.0e-11);
    close(high.samples.iter().copied(), iter::repeat_n(0.0, length), 1.0e-11);
    Ok(())
}

#[rstest]
#[case::a(Weighting::A, &[-19.1, 0.0, 1.0, -2.5])]
#[case::c(Weighting::C, &[-0.3, 0.0, -0.8, -4.4])]
fn weighting_matches_iec_61672_nominal_frequency_table(#[case] weighting: Weighting, #[case] decibels: &[f64]) -> Result<(), SpectraError> {
    let actual = response(rate(192_000.0)?, [100.0, 1000.0, 4000.0, 10_000.0].map(Frequency::new::<hertz>), [Stage::Weighting(weighting)], Direction::Forward)?;
    let levels = actual.mapv(|gain| 20.0 * gain.norm().log10());
    assert_abs_diff_eq!(levels[1], 0.0, epsilon = 1.0e-11);
    close(levels, decibels.iter().copied(), 0.12);
    Ok(())
}

#[rstest]
#[case(1, 1000.0, 707.945_784_384_138, 1_412.537_544_622_754)]
#[case(3, 1000.0, 891.250_938_133_746, 1_122.018_454_301_963)]
#[case(2, 1_188.502_227_437_018, 1000.0, 1_412.537_544_622_754)]
fn fractional_octave_edges_follow_iec_61260_base_ten(#[case] fraction: u8, #[case] center: f64, #[case] lower: f64, #[case] upper: f64) -> Result<(), SpectraError> {
    let result = bands(NonZero::new(fraction).ok_or(SpectraError::Empty)?, band(center - 0.1, center + 0.1)?)?;
    assert_eq!(result.len(), 1, "span nearest to a single preferred center");
    assert_abs_diff_eq!(result[0].start.get::<hertz>(), lower, epsilon = 1.0e-9);
    assert_abs_diff_eq!(result[0].last.get::<hertz>(), upper, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn filter_bank_reports_physical_energy_and_selects_frequency_band() -> Result<(), SpectraError> {
    let fs = 8000.0;
    let input = series(fs, (0..8000).map(|index| 2.0 * (TAU * f64::from(index) / 8.0).sin()))?;
    let outputs = bank(&input, const { NonZero::new(1).unwrap() }, band(500.0, 2000.0)?, const { NonZero::new(4).unwrap() }, Direction::ZeroPhase)?;
    assert_eq!(outputs.len(), 3, "500, 1000, 2000 Hz bands");
    assert_abs_diff_eq!(outputs[1].energy, 2.0, epsilon = 0.02);
    assert!(outputs[0].energy < 0.002, "500 Hz band leakage {}", outputs[0].energy);
    assert!(outputs[2].energy < 0.002, "2000 Hz band leakage {}", outputs[2].energy);
    assert_abs_diff_eq!(outputs[1].series.rate.get::<hertz>(), fs);
    Ok(())
}

#[rstest]
#[case::band_zero(Pass::Band(band(0.0, 500.0)?), Errors::NegativeFrequency, 0.0)]
#[case::stop_negative(Pass::Stop(band(-1.0, 500.0)?), Errors::NegativeFrequency, -1.0)]
#[case::band_nyquist(Pass::Band(band(100.0, 4000.0)?), Errors::OutsideNyquist, 4000.0)]
#[case::stop_above(Pass::Stop(band(100.0, 4001.0)?), Errors::OutsideNyquist, 4001.0)]
fn band_filter_edge_refusal_identifies_stage_and_frequency(#[case] pass: Pass, #[case] expected: Errors, #[case] rejected: f64) -> Result<(), SpectraError> {
    let sampling = rate(8000.0)?;
    let actual = response(sampling, [Frequency::new::<hertz>(100.0)], [Stage::Butterworth { pass, order: const { NonZero::new(2).unwrap() } }], Direction::Forward);
    assert_matches!(actual, Err(SpectraError::Filter { stage: 0, f0, rate, refusal }) if f0.value.to_bits() == rejected.to_bits() && rate == sampling && discriminant(&refusal) == discriminant(&expected));
    Ok(())
}

#[test]
fn arbitrary_biquad_q_refusal_names_second_stage() -> Result<(), SpectraError> {
    let actual = response(
        rate(8000.0)?,
        [Frequency::new::<hertz>(500.0)],
        [
            Stage::Butterworth { pass: Pass::Low(Frequency::new::<hertz>(2000.0)), order: const { NonZero::new(3).unwrap() } },
            Stage::Section { filter: Type::LowPass, f0: Frequency::new::<hertz>(500.0), q_value: -0.5 },
        ],
        Direction::Forward,
    );
    assert_matches!(actual, Err(SpectraError::Filter { stage: 1, f0, refusal: Errors::NegativeQ, .. }) if (f0.value - 500.0).abs() < 1e-12);
    Ok(())
}
