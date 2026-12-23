use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use ndarray::{Array1, ArrayView1, Axis};
use ndarray_conv::{ConvMode, PaddingMode};
use proptest::array::uniform;
use proptest::collection::vec;
use proptest::property_test;
use rasm_signal_processing::SpectraError;
use rasm_signal_processing::convolution::{Boundary, Product, convolve, deconvolve};
use rstest::rstest;
use uom::si::f64::{Frequency, Time};
use uom::si::frequency::hertz;
use uom::si::time::second;

use crate::fixtures::{close, series};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CONVOLUTION_AND_CORRELATION]

#[property_test]
fn full_convolution_is_commutative_and_matches_independent_polynomial_product(#[strategy = uniform(vec(-5.0_f64..5.0, 1..20))] [left, right]: [Vec<f64>; 2]) {
    let [left_series, right_series] = [&left, &right].try_map(|samples| series(20.0, samples.iter().copied()))?;
    let border = iter::repeat_n(0.0, right.len() - 1);
    let padded = Array1::from_iter(border.clone().chain(left).chain(border));
    let mut coefficients = ArrayView1::from(right.as_slice());
    coefficients.invert_axis(Axis(0));
    let expected = padded.windows(right.len()).into_iter().map(|window| window.dot(&coefficients)).collect::<Vec<_>>();
    let [actual, reversed] = [(&left_series, &right_series), (&right_series, &left_series)].try_map(|(data, kernel)| convolve(data, kernel, Product::Convolution, Boundary { .. }))?;
    close(actual.series.samples.iter().copied(), expected.iter().copied(), 1.0e-10);
    close(reversed.series.samples.iter().copied(), expected, 1.0e-10);
    assert_eq!([actual.series.rate, reversed.series.rate], [left_series.rate; 2]);
    assert_eq!([actual.lag, reversed.lag], [Time::default(); 2]);
}

#[rstest]
#[case::reflect(PaddingMode::Reflect, &[9.0, 12.0, 6.0])]
#[case::replicate(PaddingMode::Replicate, &[7.0, 12.0, 12.0])]
#[case::circular(PaddingMode::Circular, &[13.0, 12.0, 3.0])]
#[case::constant(PaddingMode::Const(7.0), &[19.0, 12.0, 21.0])]
fn padded_correlation_reads_the_actual_extended_border(#[case] padding: PaddingMode<1, f64>, #[case] expected: &[f64]) -> Result<(), SpectraError> {
    let output = convolve(&series(20.0, [1.0, 2.0, 4.0])?, &series(20.0, [2.0, -1.0, 3.0])?, Product::Correlation, Boundary { mode: ConvMode::Same, padding })?;
    close(output.series.samples.iter().copied(), expected.iter().copied(), 1.0e-11);
    assert_abs_diff_eq!(output.lag.get::<second>(), -0.05);
    Ok(())
}

#[rstest]
#[case::full_correlation(ConvMode::Full, Product::Correlation, -0.02, 100.0, &[3.0, -8.5, 2.5, 22.0, -4.5, -10.5, 2.0])]
#[case::same_convolution(ConvMode::Same, Product::Convolution, 0.01, 100.0, &[6.5, -2.5, -18.0, 10.5, 14.5])]
#[case::same_correlation(ConvMode::Same, Product::Correlation, -0.01, 100.0, &[-8.5, 2.5, 22.0, -4.5, -10.5])]
#[case::valid_convolution(ConvMode::Valid, Product::Convolution, 0.02, 100.0, &[-2.5, -18.0, 10.5])]
#[case::valid_correlation(ConvMode::Valid, Product::Correlation, 0.0, 100.0, &[2.5, 22.0, -4.5])]
#[case::strided_convolution(ConvMode::Explicit { padding: [[2, 1]], strides: [2] }, Product::Convolution, 0.0, 50.0, &[-2.0, -2.5, 10.5])]
#[case::strided_correlation(ConvMode::Explicit { padding: [[2, 1]], strides: [2] }, Product::Correlation, -0.02, 50.0, &[3.0, 2.5, -4.5])]
fn product_preserves_support_and_sample_spacing(#[case] mode: ConvMode<1>, #[case] product: Product, #[case] lag: f64, #[case] output_rate: f64, #[case] expected: &[f64]) -> Result<(), SpectraError> {
    let data = series(100.0, [1.0, -3.0, 2.0, 5.0, -1.0])?;
    let kernel = series(100.0, [-2.0, 0.5, 3.0])?;
    let result = convolve(&data, &kernel, product, Boundary { mode, .. })?;
    assert_abs_diff_eq!([result.lag.get::<second>(), result.series.rate.get::<hertz>()], [lag, output_rate]);
    close(result.series.samples.iter().copied(), expected.iter().copied(), 1.0e-11);
    Ok(())
}

#[rstest]
#[case::convolution(Product::Convolution, &[2.0, 3.0, 6.0, 12.0], 0.0)]
#[case::correlation(Product::Correlation, &[-1.0, 0.0, 0.0, 0.0], -0.05)]
fn same_mode_centres_even_kernel_with_defined_asymmetric_padding(#[case] product: Product, #[case] expected: &[f64], #[case] lag: f64) -> Result<(), SpectraError> {
    let actual = convolve(&series(20.0, [1.0, 2.0, 4.0, 8.0])?, &series(20.0, [2.0, -1.0])?, product, Boundary { mode: ConvMode::Same, .. })?;
    close(actual.series.samples.iter().copied(), expected.iter().copied(), 1.0e-11);
    assert_abs_diff_eq!(actual.lag.get::<second>(), lag);
    Ok(())
}

// --- [DECONVOLUTION]

#[rstest]
#[case::impulse_response(&[2.0, -0.6, 2.8, 0.6], &[1.0, 0.2], 0.0, &[0.0, 2.0, -1.0, 3.0, 0.0], -0.01)]
#[case::wiener_scalar_gain(&[2.0, -1.0, 3.0], &[1.0], 0.25, &[1.6, -0.8, 2.4], 0.0)]
fn deconvolution_recovers_impulse_response_and_lag(
    #[case] recording: &[f64],
    #[case] excitation: &[f64],
    #[case] regularization: f64,
    #[case] expected: &[f64],
    #[case] lag: f64,
) -> Result<(), SpectraError> {
    let [recording, excitation] = [recording, excitation].try_map(|samples| series(100.0, samples.iter().copied()))?;
    let result = deconvolve(&recording, &excitation, regularization)?;
    close(result.series.samples.iter().copied(), expected.iter().copied(), 1.0e-11);
    assert_abs_diff_eq!(result.lag.get::<second>(), lag);
    assert_eq!(result.series.rate, recording.rate);
    Ok(())
}

#[test]
fn zero_power_excitation_and_unexcited_bins_are_distinguished() -> Result<(), SpectraError> {
    let recording = series(100.0, [1.0, 2.0, 3.0])?;
    assert_matches!(deconvolve(&recording, &series(100.0, [0.0])?, 0.01), Err(SpectraError::Silent));
    let excitation = series(100.0, [1.0, -1.0])?;
    assert_matches!(deconvolve(&recording, &excitation, 0.0), Err(SpectraError::Power { frequency }) if frequency == Frequency::default());
    let regularized = deconvolve(&recording, &excitation, 0.1)?;
    close(regularized.series.samples.iter().copied(), [-5.0 / 22.0, -20.0 / 33.0, -5.0 / 22.0, 35.0 / 33.0], 1.0e-11);
    assert_abs_diff_eq!(regularized.lag.get::<second>(), -0.01);
    Ok(())
}

// --- [INPUT_REQUIREMENTS]

#[test]
fn invalid_boundary_or_stride_is_refused() -> Result<(), SpectraError> {
    let data = series(100.0, [1.0, 2.0])?;
    let kernel = series(100.0, iter::repeat_n(1.0, 4))?;
    assert_matches!(convolve(&data, &kernel, Product::Convolution, Boundary { mode: ConvMode::Valid, .. }), Err(SpectraError::Boundary { sides: [0, 0], samples: 2, taps: 4 }));
    assert_matches!(convolve(&data, &kernel, Product::Convolution, Boundary { padding: PaddingMode::Reflect, .. }), Err(SpectraError::Boundary { sides: [3, 3], samples: 2, taps: 4 }));
    assert_matches!(convolve(&data, &kernel, Product::Convolution, Boundary { mode: ConvMode::Custom { padding: [1], strides: [0] }, .. }), Err(SpectraError::Stride));
    Ok(())
}

#[rstest]
fn invalid_regularization_is_refused(#[values(-0.01, f64::NAN, f64::INFINITY)] regularization: f64) -> Result<(), SpectraError> {
    let input = series(100.0, [1.0, 2.0])?;
    assert_matches!(deconvolve(&input, &input, regularization), Err(SpectraError::Regularization { regularization: reported }) if reported.to_bits() == regularization.to_bits());
    Ok(())
}

#[test]
fn rates_must_agree_for_both_products() -> Result<(), SpectraError> {
    let first = series(100.0, [1.0, 2.0])?;
    let right = series(20.0, [1.0, -1.0])?;
    let expected = [first.rate, right.rate];
    assert_matches!(convolve(&first, &right, Product::Convolution, Boundary { .. }), Err(SpectraError::Rates { rates }) if rates == expected);
    assert_matches!(deconvolve(&first, &right, 0.0), Err(SpectraError::Rates { rates }) if rates == expected);
    Ok(())
}
