use core::f64::consts::{PI, TAU};
use core::num::NonZero;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use nalgebra::convert;
use ndarray::arr1;
use num_complex::Complex;
use rasm_signal_processing::{Average, Direction, Pass, Scaling, SpectraError, Spectrum, Stage, Taper, Trend, Welch, banded, estimate, filter, response, spectrogram, transfer};
use rstest::rstest;
use uom::si::f64::{Frequency, Time};
use uom::si::frequency::hertz;
use uom::si::time::second;

use crate::{band, close, complex_close, series};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case(Taper::Rectangular, 1.0)]
#[case(Taper::Triangular, 1.332_038)]
#[case(Taper::Hann, 1.5)]
#[case(Taper::Hamming, 1.362_826)]
#[case(Taper::BlackmanHarris, 2.004_353)]
#[case(Taper::Nuttall, 2.021_232)]
#[case(Taper::FlatTop, 3.796_958)]
fn periodogram_tone_has_calibrated_peak_and_integrated_density(
    #[case] taper: Taper,
    #[case] equivalent_noise_bandwidth: f64,
    #[values(Scaling::Density, Scaling::Spectrum)] scaling: Scaling,
) -> Result<(), SpectraError> {
    let size = const { NonZero::new(1024).unwrap() };
    let input = series(1024.0, (0..1024).map(|index| 3.0 * (PI * f64::from(index) / 2.0).sin()))?;
    let estimated = estimate(&input, Welch { segment: size, taper, scaling, .. })?;
    let total = banded(&estimated, [band(0.0, 512.0)?]);
    let (expected_total, expected_peak) = match scaling {
        Scaling::Density => (4.5, 4.5 / equivalent_noise_bandwidth),
        Scaling::Spectrum => (4.5 * equivalent_noise_bandwidth, 4.5),
    };
    assert_abs_diff_eq!(estimated.frequencies[256].get::<hertz>(), 256.0);
    assert_abs_diff_eq!(estimated.powers[256], expected_peak, epsilon = 1.0e-4);
    assert_abs_diff_eq!(total[0], expected_total, epsilon = 1.0e-4);
    Ok(())
}

#[rstest]
#[case::one(&[3.0], 9.0)]
#[case::two(&[1.0, 3.0], 5.0)]
#[case::three(&[1.0, 2.0, 9.0], 4.8)]
#[case::four(&[1.0, 2.0, 4.0, 9.0], 12.0)]
fn median_periodogram_compensates_exponential_order_statistic_bias(#[case] amplitudes: &[f64], #[case] expected: f64) -> Result<(), SpectraError> {
    let input = series(8.0, amplitudes.iter().flat_map(|amplitude| iter::repeat_n(*amplitude, 4)))?;
    let spectrum = estimate(&input, Welch { segment: const { NonZero::new(4).unwrap() }, taper: Taper::Rectangular, average: Average::Median, detrend: None, scaling: Scaling::Spectrum, .. })?;
    close(spectrum.powers, [expected, 0.0, 0.0], 1.0e-11);
    Ok(())
}

#[rstest]
#[case::even(8, &[0.0, 0.0, 2.0, 0.0, 9.0])]
#[case::odd(9, &[0.0, 0.0, 2.0, 0.0, 4.5])]
fn one_sided_spectrum_doubles_only_non_nyquist_non_dc_bins(#[case] length: u8, #[case] expected: &[f64]) -> Result<(), SpectraError> {
    let len = f64::from(length);
    let input = series(
        len,
        (0..length).map(|index| {
            let phase = TAU * f64::from(index) / len;
            3.0_f64.mul_add((4.0 * phase).cos(), 2.0 * (2.0 * phase).cos())
        }),
    )?;
    let result = estimate(&input, Welch { segment: NonZero::new(usize::from(length)).ok_or(SpectraError::Empty)?, taper: Taper::Rectangular, scaling: Scaling::Spectrum, .. })?;
    close(result.powers, expected.iter().copied(), 1.0e-11);
    Ok(())
}

#[test]
fn zero_padding_interpolates_rectangular_periodogram_without_changing_density_integral() -> Result<(), SpectraError> {
    let input = series(8.0, [1.0, -2.0, 3.0, -4.0])?;
    let result = estimate(&input, Welch { segment: const { NonZero::new(4).unwrap() }, taper: Taper::Rectangular, padding: 4, detrend: None, .. })?;
    close(result.frequencies.iter().map(Frequency::get::<hertz>), [0.0, 1.0, 2.0, 3.0, 4.0], 1.0e-12);
    assert_abs_diff_eq!(banded(&result, [band(0.0, 4.0)?])[0], 7.5, epsilon = 1.0e-11);
    assert_abs_diff_eq!(result.powers[0], 0.125, epsilon = 1.0e-11);
    assert_abs_diff_eq!(result.powers[4], 3.125, epsilon = 1.0e-11);
    Ok(())
}

#[test]
fn spectrogram_locates_frame_centres_and_resolves_amplitude_changes() -> Result<(), SpectraError> {
    let input = series(8.0, [1.0, -1.0, 1.0, -1.0, 3.0, -3.0, 3.0, -3.0])?;
    let result = spectrogram(&input, Welch { segment: const { NonZero::new(4).unwrap() }, hop: NonZero::new(4), taper: Taper::Rectangular, scaling: Scaling::Spectrum, .. })?;
    close(result.times.iter().map(Time::get::<second>), [0.25, 0.75], 1.0e-12);
    close(result.frequencies.iter().map(Frequency::get::<hertz>), [0.0, 2.0, 4.0], 1.0e-12);
    assert_eq!(result.powers.dim(), (2, 3), "frame-major powers");
    close(result.powers, [0.0, 0.0, 1.0, 0.0, 0.0, 9.0], 1.0e-11);
    Ok(())
}

#[test]
fn linear_detrending_removes_affine_ramp_not_quadratic_component() -> Result<(), SpectraError> {
    let input = series(8.0, [1.0, 4.0, 7.0, 10.0])?;
    let welch = Welch { segment: const { NonZero::new(4).unwrap() }, taper: Taper::Rectangular, scaling: Scaling::Spectrum, .. };
    let linear = estimate(&input, Welch { detrend: Some(Trend::Linear), ..welch })?;
    close(linear.powers, [0.0; 3], 1.0e-12);
    let constant = estimate(&input, Welch { detrend: Some(Trend::Constant), ..welch })?;
    close(constant.powers, [0.0, 9.0, 2.25], 1.0e-12);
    let quadratic = estimate(&series(8.0, [0.0, 1.0, 4.0, 9.0])?, Welch { detrend: Some(Trend::Linear), ..welch })?;
    close(quadratic.powers, [0.0, 1.0, 0.0], 1.0e-12);
    Ok(())
}

#[rstest]
#[case(Average::Mean)]
#[case(Average::Median)]
fn transfer_recovers_delay_and_gain_of_noiseless_signal(#[case] average: Average) -> Result<(), SpectraError> {
    let input = series(16.0, [0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0])?;
    let output = series(16.0, [0.0, 0.0, 0.0, -2.0, 0.0, 0.0, 0.0, 0.0])?;
    let transfer = transfer(&input, &output, Welch { segment: const { NonZero::new(8).unwrap() }, taper: Taper::Rectangular, detrend: None, scaling: Scaling::Spectrum, average, .. })?;
    close(transfer.frequencies.iter().map(Frequency::get::<hertz>), [0.0, 2.0, 4.0, 6.0, 8.0], 1.0e-12);
    let expected = (0..5).map(|bin| -2.0 * Complex::cis(-TAU * f64::from(bin) / 4.0)).collect::<Vec<_>>();
    complex_close(transfer.response, expected.iter().copied(), 1.0e-11);
    close(transfer.coherence, [1.0; 5], 1.0e-11);
    complex_close(transfer.cross, expected.into_iter().enumerate().map(|(bin, value)| value * if bin == 0 || bin == 4 { 1.0 / 64.0 } else { 1.0 / 32.0 }), 1.0e-11);
    Ok(())
}

#[test]
fn incoherent_frames_cancel_cross_spectrum_without_losing_auto_power() -> Result<(), SpectraError> {
    let input = series(16.0, [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0])?;
    let output = series(16.0, [2.0, 0.0, 0.0, 0.0, -2.0, 0.0, 0.0, 0.0])?;
    let actual = transfer(&input, &output, Welch { segment: const { NonZero::new(4).unwrap() }, taper: Taper::Rectangular, detrend: None, .. })?;
    close(actual.coherence, [0.0; 3], 1.0e-12);
    complex_close(actual.response, [Complex::ZERO; 3], 1.0e-12);
    Ok(())
}

#[test]
fn zero_power_transfer_names_first_unexcited_frequency() -> Result<(), SpectraError> {
    let input = series(8.0, [1.0, -1.0, 1.0, -1.0])?;
    assert_matches!(
        transfer(&input, &input, Welch { segment: const { NonZero::new(4).unwrap() }, taper: Taper::Rectangular, .. }),
        Err(SpectraError::Power { frequency }) if frequency.value == 0.0
    );
    Ok(())
}

#[rstest]
#[case(1, 0)]
#[case(5, 0)]
#[case(4, usize::MAX)]
fn segment_refusal_names_size_padding_and_input_length(#[case] length: usize, #[case] padding: usize) -> Result<(), SpectraError> {
    let input = series(8.0, [1.0, -2.0, 3.0, -4.0])?;
    let segment = NonZero::new(length).ok_or(SpectraError::Empty)?;
    assert_matches!(estimate(&input, Welch { segment, padding, .. }), Err(SpectraError::Segment { segment: found, padding: reported, samples: 4 }) if found == segment && reported == padding);
    Ok(())
}

#[test]
fn median_transfer_maintains_positive_semidefinite_spectral_matrix() -> Result<(), SpectraError> {
    let input = series(8.0, [1.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 0.0, 100.0, 0.0, 0.0, 0.0])?;
    let output = series(8.0, [100.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0])?;
    let actual = transfer(&input, &output, Welch { segment: const { NonZero::new(4).unwrap() }, taper: Taper::Rectangular, detrend: None, scaling: Scaling::Spectrum, average: Average::Median, .. })?;
    close(actual.coherence, [1.0; 3], 1.0e-12);
    complex_close(actual.response, [Complex::ONE; 3], 1.0e-12);
    complex_close(actual.cross, [0.3, 0.6, 0.3].map(Complex::from), 1.0e-12);
    Ok(())
}

#[rstest]
#[case(Scaling::Density, [12.0, 16.0])]
#[case(Scaling::Spectrum, [6.0, 8.0])]
fn banded_selects_inclusive_frequency_edges_and_preserves_scaling(#[case] scaling: Scaling, #[case] expected: [f64; 2]) -> Result<(), SpectraError> {
    let spectrum = Spectrum { frequencies: arr1(&[0.0, 2.0, 4.0, 6.0].map(Frequency::new::<hertz>)), powers: arr1(&[1.0, 2.0, 4.0, 8.0]), scaling };
    close(banded(&spectrum, [band(2.0, 4.0)?, band(5.0, 6.0)?]), expected, 1.0e-12);
    Ok(())
}

#[test]
fn transfer_matches_bilinear_first_order_butterworth_and_response() -> Result<(), SpectraError> {
    let sampling = 8000.0;
    let cutoff = 800.0;
    let length = 127;
    let stage = Stage::Butterworth { pass: Pass::Low(Frequency::new::<hertz>(cutoff)), order: const { NonZero::new(1).unwrap() } };
    let input = series(sampling, iter::once(1.0).chain(iter::repeat_n(0.0, length - 1)))?;
    let output = filter(&input, [stage], Direction::Forward)?;
    let actual = transfer(&input, &output, Welch { segment: NonZero::new(length).ok_or(SpectraError::Empty)?, taper: Taper::Rectangular, detrend: None, .. })?;
    let ratio = (PI * cutoff / sampling).tan();
    let expected = (0..length.div_ceil(2))
        .map(|bin| {
            let delay = Complex::cis(-TAU * convert::<usize, f64>(bin) / convert::<usize, f64>(length));
            ratio * (1.0 + delay) / (1.0 + ratio + (ratio - 1.0) * delay)
        })
        .collect::<Vec<_>>();
    let closed_form = response(input.rate, &actual.frequencies, [stage], Direction::Forward)?;
    complex_close(closed_form, expected.iter().copied(), 1.0e-11);
    complex_close(actual.response, expected, 1.0e-11);
    close(actual.coherence, iter::repeat_n(1.0, length.div_ceil(2)), 1.0e-11);
    Ok(())
}
