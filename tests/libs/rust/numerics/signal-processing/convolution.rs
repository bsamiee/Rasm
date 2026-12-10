use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use nalgebra::convert;
use ndarray_conv::{ConvMode, PaddingMode};
use proptest::collection::vec;
use proptest::property_test;
use rasm_signal_processing::{Boundary, Product, SpectraError, convolve, deconvolve};
use rstest::rstest;
use uom::si::frequency::hertz;
use uom::si::time::second;

use crate::{close, series};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn direct(data: &[f64], kernel: &[f64], product: Product, start: i32, count: usize, stride: usize) -> Vec<f64> {
    (0..count)
        .map(|output_index| {
            let index = i64::from(start) + convert::<usize, i64>(output_index * stride);
            kernel
                .iter()
                .enumerate()
                .map(|(kernel_index, value)| {
                    let shift = convert::<usize, i64>(kernel_index);
                    let at = match product {
                        Product::Convolution => index - shift,
                        Product::Correlation => index + shift,
                    };
                    usize::try_from(at).ok().and_then(|sample_index| data.get(sample_index)).map_or(0.0, |sample| sample * value)
                })
                .sum()
        })
        .collect()
}

#[rstest]
#[case::full_correlation(ConvMode::Full, Product::Correlation, -2, 7, 1)]
#[case::same_convolution(ConvMode::Same, Product::Convolution, 1, 5, 1)]
#[case::same_correlation(ConvMode::Same, Product::Correlation, -1, 5, 1)]
#[case::valid_convolution(ConvMode::Valid, Product::Convolution, 2, 3, 1)]
#[case::valid_correlation(ConvMode::Valid, Product::Correlation, 0, 3, 1)]
#[case::strided_convolution(ConvMode::Explicit { padding: [[2, 1]], strides: [2] }, Product::Convolution, 0, 3, 2)]
#[case::strided_correlation(ConvMode::Explicit { padding: [[2, 1]], strides: [2] }, Product::Correlation, -2, 3, 2)]
fn product_matches_direct_discrete_sum(#[case] mode: ConvMode<1>, #[case] product: Product, #[case] start: i32, #[case] count: usize, #[case] stride: usize) -> Result<(), SpectraError> {
    let data = [1.0, -3.0, 2.0, 5.0, -1.0];
    let kernel = [-2.0, 0.5, 3.0];
    let result = convolve(&series(100.0, data)?, &series(100.0, kernel)?, product, Boundary { mode, .. })?;
    assert_abs_diff_eq!(result.lag.get::<second>(), f64::from(start) / 100.0);
    assert_abs_diff_eq!(result.series.rate.get::<hertz>(), 100.0 / convert::<usize, f64>(stride));
    close(result.series.samples.iter().copied(), direct(&data, &kernel, product, start, count, stride), 1.0e-11);
    Ok(())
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

#[property_test]
fn full_convolution_is_commutative_and_matches_independent_polynomial_product(
    #[strategy = vec(-5.0_f64..5.0, 1..20)] first: Vec<f64>,
    #[strategy = vec(-5.0_f64..5.0, 1..20)] right: Vec<f64>,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let first_series = series(20.0, first.iter().copied())?;
    let right_series = series(20.0, right.iter().copied())?;
    let expected = direct(&first, &right, Product::Convolution, 0, first.len() + right.len() - 1, 1);
    let actual = convolve(&first_series, &right_series, Product::Convolution, Boundary { .. })?;
    let reversed = convolve(&right_series, &first_series, Product::Convolution, Boundary { .. })?;
    close(actual.series.samples.iter().copied(), expected.iter().copied(), 1.0e-10);
    close(reversed.series.samples.iter().copied(), expected, 1.0e-10);
    assert_abs_diff_eq!(actual.lag.get::<second>(), 0.0);
    assert_abs_diff_eq!(actual.series.rate.get::<hertz>(), 20.0);
    Ok(())
}

#[test]
fn deconvolution_recovers_known_impulse_response_and_lag() -> Result<(), SpectraError> {
    let result = deconvolve(&series(100.0, [2.0, -0.6, 2.8, 0.6])?, &series(100.0, [1.0, 0.2])?, 0.0)?;
    close(result.series.samples.iter().copied(), [0.0, 2.0, -1.0, 3.0, 0.0], 1.0e-11);
    assert_abs_diff_eq!(result.lag.get::<second>(), -0.01);
    Ok(())
}

#[test]
fn wiener_deconvolution_regularizes_flat_spectrum_by_scalar_gain() -> Result<(), SpectraError> {
    let result = deconvolve(&series(100.0, [2.0, -1.0, 3.0])?, &series(100.0, [1.0])?, 0.25)?;
    close(result.series.samples.iter().copied(), [1.6, -0.8, 2.4], 1.0e-11);
    assert_abs_diff_eq!(result.lag.get::<second>(), 0.0);
    Ok(())
}

#[test]
fn zero_power_excitation_and_unexcited_bins_are_distinguished() -> Result<(), SpectraError> {
    let recording = series(100.0, [1.0, 2.0, 3.0])?;
    assert_matches!(deconvolve(&recording, &series(100.0, [0.0])?, 0.01), Err(SpectraError::Silent));
    assert_matches!(deconvolve(&recording, &series(100.0, [1.0, -1.0])?, 0.0), Err(SpectraError::Power { frequency }) if frequency.value == 0.0);
    let regularized = deconvolve(&recording, &series(100.0, [1.0, -1.0])?, 0.1)?;
    assert_abs_diff_eq!(regularized.series.samples.sum(), 0.0, epsilon = 1.0e-11);
    Ok(())
}

#[rstest]
#[case(-0.01)]
#[case(f64::NAN)]
#[case(f64::INFINITY)]
fn invalid_regularization_is_refused(#[case] regularization: f64) -> Result<(), SpectraError> {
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
#[case::convolution(Product::Convolution, &[2.0, 3.0, 6.0, 12.0], 0.0)]
#[case::correlation(Product::Correlation, &[-1.0, 0.0, 0.0, 0.0], -0.05)]
fn same_mode_centres_even_kernel_with_defined_asymmetric_padding(#[case] product: Product, #[case] expected: &[f64], #[case] lag: f64) -> Result<(), SpectraError> {
    let actual = convolve(&series(20.0, [1.0, 2.0, 4.0, 8.0])?, &series(20.0, [2.0, -1.0])?, product, Boundary { mode: ConvMode::Same, .. })?;
    close(actual.series.samples.iter().copied(), expected.iter().copied(), 1.0e-11);
    assert_abs_diff_eq!(actual.lag.get::<second>(), lag);
    Ok(())
}
