use core::iter;

use approx::assert_abs_diff_eq;
use nalgebra::DMatrix;
use proptest::property_test;
use rasm_stats::descriptive::{Dependence, dependence, quantile};
use rstest::rstest;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::minimum(0.0, Some(1.0))]
#[case::median(0.5, Some(3.0))]
#[case::maximum(1.0, Some(9.0))]
#[case::below_zero(-0.01, None)]
#[case::above_one(1.01, None)]
#[case::not_a_probability(f64::NAN, None)]
fn weighted_quantile_counts_repetitions_not_distinct_values(#[case] probability: f64, #[case] expected: Option<f64>) {
    assert_eq!(quantile([(9.0, 1), (1.0, 2), (3.0, 3), (-100.0, 0)], probability), expected, "expanded sample [1, 1, 3, 3, 3, 9] at {probability}");
}

#[test]
fn weighted_median_interpolates_between_the_two_central_observations() {
    assert_eq!(quantile([(9.0, 2), (3.0, 2)], 0.5), Some(6.0));
}

#[test]
fn weighted_quantile_accepts_frequencies_beyond_a_materialized_sample() {
    assert_eq!(quantile([(12.0, 1), (3.0, usize::MAX), (9.0, usize::MAX)], 0.25), Some(3.0));
    assert_eq!(quantile([(12.0, 1), (3.0, usize::MAX), (9.0, usize::MAX)], 0.75), Some(9.0));
}

#[property_test]
fn frequency_quantile_agrees_with_explicit_repetitions(#[strategy = proptest::collection::vec((-8_i8..8, 0_usize..5), ..40)] rows: Vec<(i8, usize)>, #[strategy = 0.0..=1.0_f64] probability: f64) {
    let expanded = rows.iter().flat_map(|&(value, count)| iter::repeat_n((f64::from(value), 1), count));
    proptest::prop_assert_eq!(quantile(rows.iter().map(|&(value, count)| (f64::from(value), count)), probability), quantile(expanded, probability));
}

#[rstest]
#[case::no_values(&[])]
#[case::zero_frequencies(&[(10.0, 0), (2.0, 0)])]
fn quantile_is_absent_without_observations(#[case] frequencies: &[(f64, usize)]) {
    assert_eq!(quantile(frequencies.iter().copied(), 0.5), None, "no observations in {frequencies:?}");
}

#[rstest]
#[case::covariance(Dependence::Covariance, [7.8, 23.0 / 6.0, 28.0 / 3.0, 11.0 / 3.0, 22.0 / 3.0, 139.0 / 12.0])]
#[case::pearson(Dependence::Pearson, [1.0, 0.646_669_790_682_863_2, 0.969_560_705_490_221_2, 1.0, 0.987_829_161_147_261_9, 1.0])]
#[case::spearman(Dependence::Spearman, [1.0, 0.316_227_766_016_837_94, 0.948_683_298_050_513_8, 1.0, 0.866_025_403_784_438_7, 1.0])]
fn dependence_uses_pairwise_complete_observations_and_average_tie_ranks(#[case] measure: Dependence, #[case] entries: [f64; 6]) {
    let [xx, xy, xz, yy, yz, zz] = entries;
    let observations = DMatrix::from_row_slice(3, 5, &[1.0, 2.0, 2.0, 4.0, 8.0, 3.0, f64::NAN, 1.0, 1.0, 5.0, f64::NAN, 0.0, 2.0, 3.0, 8.0]);
    let expected = DMatrix::from_row_slice(3, 3, &[xx, xy, xz, xy, yy, yz, xz, yz, zz]);
    let actual = dependence(observations.as_view(), measure);
    assert_eq!(actual.shape(), expected.shape());
    assert_abs_diff_eq!((actual - expected).norm(), 0.0, epsilon = 1.0e-12);
}

#[rstest]
#[case::pearson(Dependence::Pearson)]
#[case::spearman(Dependence::Spearman)]
fn correlation_is_undefined_for_constant_variables_or_no_complete_pair(#[case] measure: Dependence) {
    let observations = DMatrix::from_row_slice(3, 4, &[1.0, 2.0, f64::NAN, f64::NAN, f64::NAN, f64::NAN, 3.0, 4.0, 9.0, 9.0, 9.0, 9.0]);
    let actual = dependence(observations.as_view(), measure);
    assert_eq!(actual.map(f64::is_nan), DMatrix::from_row_slice(3, 3, &[false, true, true, true, false, true, true, true, true]));
    assert_abs_diff_eq!(actual[(0, 0)], 1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(actual[(1, 1)], 1.0, epsilon = 1.0e-12);
}

#[property_test]
fn correlations_are_symmetric_bounded_and_spearman_is_monotone_invariant(#[strategy = proptest::collection::vec((-30_i16..30, -30_i16..30, -30_i16..30), 1..40)] rows: Vec<(i16, i16, i16)>) {
    let observations =
        DMatrix::from_iterator(3, rows.len() + 2, iter::chain([[-40.0, 50.0, 0.0], [40.0, -50.0, 1.0]], rows.into_iter().map(|(x, y, z)| [f64::from(x), f64::from(y), f64::from(z)])).flatten());
    let pearson = dependence(observations.as_view(), Dependence::Pearson);
    let spearman = dependence(observations.as_view(), Dependence::Spearman);
    [&pearson, &spearman].into_iter().try_for_each(|matrix| {
        proptest::prop_assert!(matrix.iter().all(|value| (-1.0..=1.0).contains(value)), "correlation bounds: {matrix}");
        proptest::prop_assert_eq!(matrix, &matrix.transpose(), "correlation symmetry");
        proptest::prop_assert!(matrix.diagonal().iter().all(|diagonal| (diagonal - 1.0).abs() < 1.0e-12), "nonconstant variables correlate with themselves: {matrix}");
        Ok(())
    })?;
    let transformed = observations.map(|value| value.powi(3) + 10.0);
    let transformed_ranks = dependence(transformed.as_view(), Dependence::Spearman);
    proptest::prop_assert!((&spearman - transformed_ranks).norm() < 1.0e-12, "strictly increasing cubic preserves rank correlation");
}
