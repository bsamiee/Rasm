use core::assert_matches;

use approx::{assert_abs_diff_eq, assert_relative_eq};
use nalgebra::{DMatrix, DVector, Matrix2xX};
use rasm_numerical_analysis::{AnalysisError, Breakdown, Input, Interpolant, Kernel, Observations, barycentric, constrain, design, gradients, interpolate, krige, predict, triangulate};
use rstest::rstest;
use typed_floats::as_const;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn design_builds_exact_multivariate_monomial_matrix() {
    let exponents = DMatrix::from_column_slice(2, 3, &[0_u8, 0, 1, 0, 1, 2]);
    let sites = DMatrix::from_column_slice(2, 2, &[2.0, 3.0, -1.0, 4.0]);
    let matrix = design(&exponents, &sites.as_view());
    assert_abs_diff_eq!(matrix[(0, 0)], 1.0, epsilon = 1.0e-15);
    assert_abs_diff_eq!(matrix[(0, 1)], 2.0, epsilon = 1.0e-15);
    assert_abs_diff_eq!(matrix[(0, 2)], 18.0, epsilon = 1.0e-15);
    assert_abs_diff_eq!(matrix[(1, 0)], 1.0, epsilon = 1.0e-15);
    assert_abs_diff_eq!(matrix[(1, 1)], -1.0, epsilon = 1.0e-15);
    assert_abs_diff_eq!(matrix[(1, 2)], -16.0, epsilon = 1.0e-15);
}

#[test]
fn triangulation_interpolants_barycentric_and_gradients_reproduce_affine_plane() -> Result<(), Failure> {
    let coords = [0.0, 0.0, 4.0, 0.0, 4.0, 4.0, 0.0, 4.0, 2.0, 2.0, 1.0, 3.0, 3.0, 1.0];
    let sites = Matrix2xX::from_column_slice(&coords);
    let plane = |x: f64, y: f64| 2.0_f64.mul_add(x, (-3.0_f64).mul_add(y, 5.0));
    let values = DVector::from_iterator(sites.ncols(), sites.column_iter().map(|col| plane(col[0], col[1])));
    let mesh = triangulate(sites.as_view(), values.as_view())?;
    let cdt = constrain(sites.as_view(), values.as_view(), &[[0, 2]])?;
    let queries = Matrix2xX::from_column_slice(&[2.0, 2.0, 1.5, 2.25, 10.0, 10.0]);

    let nearest = interpolate(&mesh, queries.as_view(), Interpolant::NearestNeighbor)?;
    assert_abs_diff_eq!(nearest[0].ok_or(Failure::Missing(Missing::NearestAtSite))?, plane(2.0, 2.0), epsilon = 1.0e-12);

    let natural = interpolate(&mesh, queries.as_view(), Interpolant::NaturalNeighbor)?;
    assert_abs_diff_eq!(natural[1].ok_or(Failure::Missing(Missing::InteriorNaturalNeighbor))?, plane(1.5, 2.25), epsilon = 1.0e-11);
    assert_eq!(natural[2], None, "outside convex hull returns None");

    let gradient_interp = interpolate(&mesh, queries.as_view(), Interpolant::Gradient(as_const!(PositiveFinite, 1.0)))?;
    assert_abs_diff_eq!(gradient_interp[1].ok_or(Failure::Missing(Missing::InteriorGradientInterp))?, plane(1.5, 2.25), epsilon = 1.0e-10);

    let bary = barycentric(&cdt, queries.as_view())?;
    assert_abs_diff_eq!(bary[1].ok_or(Failure::Missing(Missing::InteriorBarycentric))?, plane(1.5, 2.25), epsilon = 1.0e-11);
    assert_eq!(bary[2], None, "barycentric outside hull returns None");

    let slopes = gradients(&mesh, queries.as_view())?;
    let [gx, gy] = slopes[1].ok_or(Failure::Missing(Missing::InteriorGradient))?;
    assert_abs_diff_eq!(gx, 2.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(gy, -3.0, epsilon = 1.0e-10);
    assert_eq!(slopes[2], None, "gradients outside hull returns None");
    Ok(())
}

#[rstest]
#[case::self_loop(&[[0, 0]])]
#[case::out_of_bounds(&[[0, 9]])]
#[case::crossing_diagonals(&[[0, 2], [1, 3]])]
fn constrain_refuses_invalid_and_crossing_breaklines(#[case] breaklines: &[[usize; 2]]) {
    let sites = Matrix2xX::from_column_slice(&[0.0, 0.0, 1.0, 0.0, 1.0, 1.0, 0.0, 1.0]);
    let values = DVector::from_vec(vec![0.0, 1.0, 2.0, 1.0]);
    assert_matches!(
        constrain(sites.as_view(), values.as_view(), breaklines),
        Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Breakline { .. })),
        "invalid breaklines refused",
    );
}

#[rstest]
#[case::exponential(Kernel::Exponential)]
#[case::matern32(Kernel::Matern32)]
#[case::matern52(Kernel::Matern52)]
#[case::gaussian(Kernel::Gaussian)]
fn kriging_interpolates_noiseless_training_sites_with_zero_variance_and_exact_drift(#[case] kernel: Kernel) -> Result<(), Failure> {
    let sites = DMatrix::from_column_slice(2, 6, &[0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 2.0, 2.0, 1.0, 0.5, 0.5, 1.5]);
    let values = DMatrix::from_iterator(1, 6, sites.column_iter().map(|col| 3.0_f64.mul_add(col[0], (-2.0_f64).mul_add(col[1], 1.0))));
    let observations = Observations::new(sites.clone(), values.clone(), None)?;
    let drift = DMatrix::from_column_slice(2, 3, &[0_u8, 0, 1, 0, 0, 1]);
    let lengths = [as_const!(StrictlyPositiveFinite, 1.5), as_const!(StrictlyPositiveFinite, 1.5)];
    let model = krige(&observations, kernel, &lengths, as_const!(StrictlyPositiveFinite, 1.0), None, drift)?;
    assert_abs_diff_eq!(model.drift.coefficients[(0, 0)], 1.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(model.drift.coefficients[(1, 0)], 3.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(model.drift.coefficients[(2, 0)], -2.0, epsilon = 1.0e-10);

    let at_training = predict(&model, sites.as_view())?;
    (0..sites.ncols()).for_each(|idx| {
        assert_abs_diff_eq!(at_training[0].mean[idx], values[(0, idx)], epsilon = 1.0e-10);
        assert_abs_diff_eq!(at_training[0].variance[idx], 0.0, epsilon = 1.0e-10);
    });

    let query = DMatrix::from_column_slice(2, 1, &[1.2, 1.1]);
    let away = predict(&model, query.as_view())?;
    assert_abs_diff_eq!(away[0].mean[0], 3.0_f64.mul_add(1.2, (-2.0_f64).mul_add(1.1, 1.0)), epsilon = 1.0e-10);
    assert!(away[0].variance[0] > 0.0, "prediction variance is strictly positive away from training sites");
    Ok(())
}

#[rstest]
#[case::matern32(Kernel::Matern32, 746.0 / 3.0_f64.sqrt(), 7.755_987_527_083_237e-172)]
#[case::matern52(Kernel::Matern52, 746.0 / 5.0_f64.sqrt(), 1.933_829_684_368_785_5e-169)]
fn kriging_preserves_subnormal_matern_correlations(#[case] kernel: Kernel, #[case] distance: f64, #[case] expected: f64) -> Result<(), Failure> {
    let sites = DMatrix::from_row_slice(1, 2, &[0.0, 4.0 * distance]);
    let values = DMatrix::from_row_slice(1, 2, &[1.0e150, -1.0e150]);
    let observations = Observations::new(sites, values, None)?;
    let drift = DMatrix::from_column_slice(1, 1, &[0_u8]);
    let lengths = [as_const!(StrictlyPositiveFinite, 1.0)];
    let model = krige(&observations, kernel, &lengths, as_const!(StrictlyPositiveFinite, 1.0), None, drift)?;
    let pred = predict(&model, DMatrix::from_row_slice(1, 1, &[distance]).as_view())?;
    assert_relative_eq!(pred[0].mean[0], expected, epsilon = 0.0, max_relative = 0.01);
    assert_abs_diff_eq!(pred[0].variance[0], 1.5, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn krige_refuses_duplicate_sites_collinear_drift_and_shape_mismatches() -> Result<(), Failure> {
    let duplicate = Observations::new(DMatrix::from_row_slice(1, 3, &[0.0, 0.0, 1.0]), DMatrix::from_row_slice(1, 3, &[1.0, 1.0, 2.0]), None)?;
    let lengths = [as_const!(StrictlyPositiveFinite, 1.0)];
    let const_drift = DMatrix::from_column_slice(1, 1, &[0_u8]);
    assert_matches!(
        krige(&duplicate, Kernel::Gaussian, &lengths, as_const!(StrictlyPositiveFinite, 1.0), None, const_drift.clone()),
        Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Point { breakdown: Breakdown::Kernel, .. })),
        "duplicate noiseless sites break kernel positive definiteness",
    );

    let collinear = Observations::new(DMatrix::from_column_slice(2, 4, &[0.0, 0.0, 1.0, 0.0, 2.0, 0.0, 3.0, 0.0]), DMatrix::from_row_slice(1, 4, &[0.0, 1.0, 2.0, 3.0]), None)?;
    let linear_drift = DMatrix::from_column_slice(2, 3, &[0_u8, 0, 1, 0, 0, 1]);
    let two_lengths = [as_const!(StrictlyPositiveFinite, 1.0), as_const!(StrictlyPositiveFinite, 1.0)];
    assert_matches!(
        krige(&collinear, Kernel::Exponential, &two_lengths, as_const!(StrictlyPositiveFinite, 1.0), None, linear_drift),
        Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Drift { .. })),
        "collinear sites produce rank-deficient drift Gram matrix",
    );

    let valid = Observations::new(DMatrix::from_row_slice(1, 3, &[0.0, 1.0, 2.0]), DMatrix::from_row_slice(1, 3, &[0.0, 1.0, 4.0]), None)?;
    assert_matches!(
        krige(&valid, Kernel::Exponential, &two_lengths, as_const!(StrictlyPositiveFinite, 1.0), None, const_drift),
        Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Shape { input: Input::Lengths, expected: 1, found: 2 })),
        "mismatched length-scale count refused",
    );
    Ok(())
}
