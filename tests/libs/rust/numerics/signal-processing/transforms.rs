use core::assert_matches;
use core::f64::consts::{PI, TAU};
use core::num::NonZero;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use nalgebra::convert;
use ndarray::{Array1, Array2, Axis, arr1, arr2};
use num_complex::Complex;
use proptest::collection::vec;
use proptest::property_test;
use rasm_signal_processing::{Band, Rate, Samples, SpectraError, Transform, analytic, cosine, fourier, frequencies, resample, signal, spectrum, zoom};
use rstest::rstest;
use rustfft::FftDirection::{Forward, Inverse};
use uom::si::f64::Frequency;
use uom::si::frequency::hertz;

use crate::{band, close, complex_close, rate, series};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn dft(samples: &[Complex<f64>], cycles: f64) -> Complex<f64> { samples.iter().enumerate().map(|(index, &sample)| sample * Complex::cis(-TAU * cycles * convert::<usize, f64>(index))).sum() }

#[rstest]
#[case(1)]
#[case(2)]
#[case(7)]
#[case(8)]
fn transforms_match_direct_dft_and_dct(#[case] length: usize) -> Result<(), SpectraError> {
    let size = convert::<usize, f64>(length);
    let input = Array1::from_shape_fn(length, |index| convert::<usize, f64>(index).sin() + 0.4);
    let complex = input.mapv(Complex::from);
    let data = complex.to_vec();
    let expected = (0..length).map(|bin| dft(&data, convert::<usize, f64>(bin) / size)).collect::<Vec<_>>();
    let full = fourier(&complex, [Axis(0)], Forward)?;
    complex_close(full.iter().copied(), expected.iter().copied(), 1.0e-11);
    complex_close(fourier(&full, [Axis(0)], Inverse)?, complex, 1.0e-11);
    assert_abs_diff_eq!(full.iter().map(Complex::norm_sqr).sum::<f64>() / size, input.dot(&input), epsilon = 1.0e-11);
    let half = spectrum(&input, Axis(0), [])?;
    complex_close(half.iter().copied(), expected.into_iter().take(length / 2 + 1), 1.0e-11);
    close(signal(&half, Axis(0), length, [])?, input.iter().copied(), 1.0e-11);
    let dct = cosine(&input, [Axis(0)], Forward)?;
    close(
        dct.iter().copied(),
        (0..length).map(|bin| 2.0 * input.iter().enumerate().map(|(sample, value)| value * (PI * (convert::<usize, f64>(sample) + 0.5) * convert::<usize, f64>(bin) / size).cos()).sum::<f64>()),
        1.0e-11,
    );
    close(cosine(&dct, [Axis(0)], Inverse)?, input, 1.0e-11);
    Ok(())
}

#[property_test]
fn real_fft_inversion_and_parseval(#[strategy = vec(-20.0_f64..20.0, 1..65)] values: Vec<f64>) -> Result<(), proptest::test_runner::TestCaseError> {
    let input = Array1::from_vec(values);
    let length = input.len();
    let bins = spectrum(&input, Axis(0), [])?;
    let reconstructed = signal(&bins, Axis(0), length, [])?;
    close(reconstructed, input.iter().copied(), 1.0e-11);
    let energy = bins.iter().enumerate().map(|(index, bin)| if index == 0 || index * 2 == length { bin.norm_sqr() } else { 2.0 * bin.norm_sqr() }).sum::<f64>();
    assert_abs_diff_eq!(energy / convert::<usize, f64>(length), input.dot(&input), epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn two_dimensional_fft_matches_separable_direct_transform() -> Result<(), SpectraError> {
    let real = arr2(&[[1.0, 2.0, -3.0], [0.5, 7.0, 0.0]]);
    let actual = spectrum(&real, Axis(1), [Axis(0)])?;
    let expected = Array2::from_shape_fn((2, 2), |(row, column)| {
        real.indexed_iter()
            .map(|((sample_row, sample_column), &value)| value * Complex::cis(-TAU * (convert::<usize, f64>(row * sample_row) / 2.0 + convert::<usize, f64>(column * sample_column) / 3.0)))
            .sum()
    });
    assert_eq!(actual.dim(), (2, 2), "half spectrum shape on axis 1");
    complex_close(actual.iter().copied(), expected, 1.0e-11);
    close(signal(&actual, Axis(1), 3, [Axis(0)])?, real, 1.0e-11);
    Ok(())
}

#[rstest]
#[case(15, 4)]
#[case(16, 3)]
fn analytic_cosine_is_positive_frequency_phasor(#[case] length: u32, #[case] harmonic: u32) -> Result<(), SpectraError> {
    let phases = (0..length).map(|index| TAU * f64::from(index * harmonic) / f64::from(length));
    let input = Array1::from_iter(phases.clone().map(f64::cos));
    complex_close(analytic(&input, Axis(0))?, phases.map(Complex::cis), 1.0e-11);
    Ok(())
}

#[rstest]
#[case(1)]
#[case(13)]
fn zoom_samples_arbitrary_fractional_frequencies(#[case] bins: u8) -> Result<(), SpectraError> {
    let input = arr1(&[Complex::new(0.5, -1.0), Complex::new(2.0, 0.1), Complex::new(-4.1, 2.0), Complex::new(2.0, 3.0), Complex::new(-2.0, 4.0)]);
    let count = NonZero::new(usize::from(bins)).ok_or(SpectraError::Empty)?;
    let actual = zoom(&input, Axis(0), rate(100.0)?, band(3.1, 30.7)?, count)?;
    let values = input.to_vec();
    complex_close(actual, (0..bins).map(|bin| dft(&values, (3.1 + 27.6 * f64::from(bin) / f64::from((bins - 1).max(1))) / 100.0)), 1.0e-11);
    Ok(())
}

#[rstest]
#[case(16, 9, 3)]
#[case(9, 16, 3)]
#[case(16, 33, 8)]
#[case(33, 16, 8)]
fn resample_reconstructs_periodic_sinusoid_including_nyquist_fold(#[case] count: u32, #[case] target: u32, #[case] harmonic: u32) -> Result<(), SpectraError> {
    let waveform = |length| (0..length).map(move |index| (TAU * f64::from(index * harmonic) / f64::from(length)).cos());
    let input = series(f64::from(count), waveform(count))?;
    let actual = resample(&input, rate(f64::from(target))?)?;
    assert_abs_diff_eq!(actual.rate.get::<hertz>(), f64::from(target));
    close(actual.samples.iter().copied(), waveform(target), 1.0e-11);
    Ok(())
}

#[rstest]
#[case::odd(5, &[0.0, 10.0, 20.0, -20.0, -10.0])]
#[case::even(4, &[0.0, 10.0, -20.0, -10.0])]
fn complex_frequency_order_follows_dft_bin_order(#[case] len: u8, #[case] expected: &[f64]) -> Result<(), SpectraError> {
    let actual = frequencies(rate(f64::from(len) * 10.0)?, NonZero::new(usize::from(len)).ok_or(SpectraError::Empty)?, Transform::Complex);
    close(actual.iter().map(Frequency::get::<hertz>), expected.iter().copied(), 1.0e-12);
    Ok(())
}

#[test]
fn transform_axis_and_half_shape_refusals_are_precise() {
    let real = arr1(&[1.0, -2.0, 3.0]);
    let complex = real.mapv(Complex::from);
    assert_matches!(spectrum(&real, Axis(1), []), Err(SpectraError::Axis { axis: 1, dimensions: 1 }));
    assert_matches!(spectrum(&real, Axis(0), [Axis(0)]), Err(SpectraError::Half { axis: 0 }));
    assert_matches!(signal(&complex, Axis(0), 3, []), Err(SpectraError::Bins { axis: 0, expected: 2, found: 3 }));
}

#[rstest]
#[case(0.0)]
#[case(-100.0)]
#[case(f64::NAN)]
#[case(f64::INFINITY)]
fn invalid_sample_rates_are_refused(#[case] hz: f64) {
    assert_matches!(Rate::try_new(Frequency::new::<hertz>(hz)), Err(SpectraError::Rate { rate }) if rate.get::<hertz>().to_bits() == hz.to_bits());
}

#[rstest]
#[case(3.0, 3.0)]
#[case(3.0, 1.0)]
#[case(f64::NAN, 10.0)]
#[case(1.0, f64::INFINITY)]
fn invalid_band_edges_are_refused(#[case] low: f64, #[case] high: f64) {
    let range = RangeInclusive { start: Frequency::new::<hertz>(low), last: Frequency::new::<hertz>(high) };
    assert_matches!(Band::try_new(range), Err(SpectraError::Band { band }) if band.start.value.to_bits() == low.to_bits() && band.last.value.to_bits() == high.to_bits());
}

#[test]
fn samples_validate_empty_and_nonfinite_input() {
    assert_matches!(Samples::try_new(Array1::zeros(0)), Err(SpectraError::Empty));
    assert_matches!(Samples::try_new(arr1(&[1.0, f64::NAN, 2.0])), Err(SpectraError::Sample { index: 1 }));
}

#[test]
fn real_cosine_and_zoom_frequencies_match_their_transform_domains() -> Result<(), SpectraError> {
    let sampling = rate(48.0)?;
    let count = const { NonZero::new(6).unwrap() };
    let real = frequencies(sampling, count, Transform::Real);
    close(real.iter().map(Frequency::get::<hertz>), [0.0, 8.0, 16.0, 24.0], 1.0e-12);
    let cosine_bins = frequencies(sampling, count, Transform::Cosine);
    close(cosine_bins.iter().map(Frequency::get::<hertz>), [0.0, 4.0, 8.0, 12.0, 16.0, 20.0], 1.0e-12);
    let zoom_bins = frequencies(sampling, count, Transform::Zoom(band(2.5, 10.0)?));
    close(zoom_bins.iter().map(Frequency::get::<hertz>), [2.5, 4.0, 5.5, 7.0, 8.5, 10.0], 1.0e-12);
    Ok(())
}
