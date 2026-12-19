use core::num::NonZero;
use core::range::RangeInclusive;
use core::{assert_matches, iter};

use approx::{assert_abs_diff_eq, assert_relative_eq};
use nalgebra::DVector;
use num_dual::{Dual, Dual64, DualNum as _};
use proptest::property_test;
use rasm_numerical_analysis::roots::SearchControl;
use rasm_numerical_analysis::{AnalysisError, Input, roots};
use rasm_stats::Bounds;
use typed_floats::as_const;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[property_test]
fn companion_roots_recover_the_factors_of_an_expanded_product(#[strategy = -8.0_f64..-4.0] start: f64, #[strategy = proptest::collection::vec(0.5_f64..3.0, 0..5)] gaps: Vec<f64>) {
    let factors = Vec::from_iter(iter::once(start).chain(gaps).scan(0.0, |held, step| {
        *held += step;
        Some(*held)
    }));
    let expanded = factors.iter().fold(vec![1.0], |product, factor| {
        let (raised, scaled) = (iter::once(0.0).chain(product.iter().copied()), product.iter().map(|coefficient| -factor * coefficient).chain([0.0]));
        Vec::from_iter(iter::zip(raised, scaled).map(|(raised, scaled)| raised + scaled))
    });
    let mut found = roots::polynomial(&expanded).map_err(|errors| proptest::test_runner::TestCaseError::fail(format!("{errors:?}")))?;
    found.sort_by(|left, right| left.value.re.total_cmp(&right.value.re));
    proptest::prop_assert_eq!(found.len(), factors.len(), "one root per factor of {:?}", factors);
    iter::zip(&factors, &found).try_for_each(|(factor, root)| {
        proptest::prop_assert!((root.value.re - factor).abs() <= 1.0e-8 * factor.abs().max(1.0) && root.value.im.abs() <= 1.0e-8, "root {:?} for factor {}", root, factor);
        Ok(())
    })?;
}

#[test]
fn polynomial_and_real_handle_complex_zero_constant_scaled_and_invalid_inputs() -> Result<(), Failure> {
    let mut imag = roots::polynomial(&[5.0, -2.0, 1.0])?;
    imag.sort_by(|left, right| left.value.im.total_cmp(&right.value.im));
    assert_eq!(imag.len(), 2, "quadratic with complex conjugate roots");
    assert_abs_diff_eq!(imag[0].value.re, 1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(imag[0].value.im, -2.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(imag[1].value.re, 1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(imag[1].value.im, 2.0, epsilon = 1.0e-12);
    assert!(roots::real(&[5.0, -2.0, 1.0], RangeInclusive { start: -10.0, last: 10.0 })?.is_empty(), "complex-only polynomial has no real roots");

    let with_zeros = roots::real(&[0.0, 0.0, -1.0, 0.0, 1.0], RangeInclusive { start: -2.0, last: 2.0 })?;
    assert_eq!(with_zeros.len(), 3, "x^2(x^2 - 1) has distinct real roots -1, 0, 1");
    assert_abs_diff_eq!(with_zeros[0], -1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(with_zeros[1], 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(with_zeros[2], 1.0, epsilon = 1.0e-12);

    assert!(roots::polynomial(&[42.0])?.is_empty(), "constant non-zero polynomial has no roots");
    assert_matches!(roots::polynomial(&[0.0, 0.0]), Err(errors) if errors.iter().all(|error| matches!(error, AnalysisError::Zero)), "zero polynomial refused");
    assert_matches!(roots::polynomial(&[1.0, f64::NAN, 1.0]), Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Coefficient { index: 1, .. })), "NaN coefficient refused");

    let huge = roots::real(&[1.0e150, -3.0e150, 2.0e150], RangeInclusive { start: 0.0, last: 2.0 })?;
    assert_eq!(huge.len(), 2, "scaled polynomial 2x^2 - 3x + 1 = 0");
    assert_abs_diff_eq!(huge[0], 0.5, epsilon = 1.0e-12);
    assert_abs_diff_eq!(huge[1], 1.0, epsilon = 1.0e-12);
    Ok(())
}

#[property_test]
fn bracketed_roots_recover_each_sign_change_of_a_factored_product(#[strategy = -8.0_f64..-4.0] start: f64, #[strategy = proptest::collection::vec(0.5_f64..3.0, 0..5)] gaps: Vec<f64>) {
    let factors = Vec::from_iter(iter::once(start).chain(gaps).scan(0.0, |held, step| {
        *held += step;
        Some(*held)
    }));
    let product = |at: f64| factors.iter().map(|factor| at - factor).product::<f64>();
    let interval = Bounds::try_new(RangeInclusive { start: -10.0, last: 20.0 })?;
    let found = roots::bracketed(product, interval, const { NonZero::new(600).unwrap() }, None, SearchControl::default())
        .map_err(|errors| proptest::test_runner::TestCaseError::fail(format!("{errors:?}")))?;
    proptest::prop_assert_eq!(found.len(), factors.len(), "one root per factor of {:?}: {:?}", factors, found);
    iter::zip(&factors, &found).try_for_each(|(factor, root)| {
        proptest::prop_assert!((root - factor).abs() <= 1.0e-9 * factor.abs().max(1.0), "root {} for factor {}", root, factor);
        Ok(())
    })?;
}

#[test]
fn bracketed_handles_tangent_root_simple_pole_exact_node_and_nan_function() -> Result<(), Failure> {
    let interval = Bounds::try_new(RangeInclusive { start: 0.0, last: 3.0 })?;
    let tangent = roots::bracketed(|x| (x - 1.237).powi(2), interval, const { NonZero::new(60).unwrap() }, None, SearchControl::default())?;
    assert_eq!(tangent.len(), 1, "even-multiplicity tangent root found");
    assert_abs_diff_eq!(tangent[0], 1.237, epsilon = 1.0e-6);

    let pole = roots::bracketed(|x| 1.0 / (x - 1.37), interval, const { NonZero::new(60).unwrap() }, None, SearchControl::default())?;
    assert!(pole.is_empty(), "simple pole is rejected without producing spurious root");

    let exact_node = roots::bracketed(|x| x - 1.5, interval, const { NonZero::new(4).unwrap() }, None, SearchControl::default())?;
    assert_eq!(exact_node, vec![1.5], "exact grid node root captured directly");

    let non_finite = roots::bracketed(|_| f64::NAN, interval, const { NonZero::new(4).unwrap() }, None, SearchControl::default());
    assert_matches!(non_finite, Err(errors) if errors.iter().any(|error| matches!(error, AnalysisError::Function { .. })), "non-finite function refused");
    Ok(())
}

#[test]
fn minimum_system_and_sensitivity_match_analytical_solutions_and_refuse_singularities() -> Result<(), Failure> {
    let interval = Bounds::try_new(RangeInclusive { start: -2.0, last: 4.0 })?;
    let (arg_min, val_min) = roots::minimum(|x| Ok((x - 1.3).mul_add(x - 1.3, 2.0)), interval, as_const!(StrictlyPositiveFinite, 1.0e-10), SearchControl::default())?;
    assert_abs_diff_eq!(arg_min, 1.3, epsilon = 1.0e-8);
    assert_abs_diff_eq!(val_min, 2.0, epsilon = 1.0e-12);

    let solved =
        roots::system(|point| DVector::from_vec(vec![point[0].powi(2) + point[1].powi(2) - 3.0, point[1].clone() - point[0].powi(2) + 1.0]), DVector::from_vec(vec![1.0, 1.0]), roots::Newton { .. })?;
    assert_relative_eq!(solved[0], 2.0_f64.sqrt(), max_relative = 1.0e-11);
    assert_relative_eq!(solved[1], 1.0, max_relative = 1.0e-11);

    let mismatched = roots::system(|point| DVector::from_vec(vec![point[0].clone()]), DVector::from_vec(vec![1.0, 2.0]), roots::Newton { .. });
    assert_matches!(mismatched, Err(AnalysisError::Shape { input: Input::Equations, expected: 2, found: 1 }), "equation count mismatch refused");

    let singular = roots::system(|point| DVector::from_vec(vec![&point[0] + &point[1] - 1.0, &point[0] + &point[1] - 2.0]), DVector::from_vec(vec![0.0, 0.0]), roots::Newton { .. });
    assert_matches!(singular, Err(AnalysisError::System { .. }), "singular Jacobian refused");

    let derived = roots::sensitivity::<_, Dual64, Dual<Dual64>>(|root, &param| root * root - param, |dual| dual.re.is_finite() && dual.eps.is_finite(), &[2.0], &Dual64::from(4.0).derivative())?;
    assert_abs_diff_eq!(derived[0].re, 2.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(derived[0].eps, 0.25, epsilon = 1.0e-12);

    let tangent_fail =
        roots::sensitivity::<_, Dual64, Dual<Dual64>>(|root, &param| (root - param).powi(2), |dual| dual.re.is_finite() && dual.eps.is_finite(), &[2.0], &Dual64::from(2.0).derivative());
    assert_matches!(tangent_fail, Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Tangent { .. })), "zero derivative root refused as Tangent");
    Ok(())
}

#[test]
fn sensitivity_of_negative_quadratic_root_has_negative_derivative() -> Result<(), Failure> {
    let derived = roots::sensitivity::<_, Dual64, Dual<Dual64>>(|value, &param| value * value - param, |dual| dual.re.is_finite() && dual.eps.is_finite(), &[-2.5], &Dual64::from(6.25).derivative())?;
    assert_abs_diff_eq!(derived[0].re, -2.5, epsilon = 1.0e-12);
    assert_abs_diff_eq!(derived[0].eps, -0.2, epsilon = 1.0e-12);
    Ok(())
}
