use core::assert_matches;
use core::f64::consts::{FRAC_1_SQRT_2, FRAC_PI_2, PI, TAU};
use core::num::NonZero;
use core::range::RangeInclusive;

use approx::{assert_abs_diff_eq, assert_relative_eq};
use nalgebra::{DVector, MatrixXx3, Unit, Vector3};
use nonempty_collections::nev;
use num_dual::{Dual64, DualNum as _};
use proptest::property_test;
use rasm_numerical_analysis::{AnalysisError, Domain, Exponent, ExponentError, Input, Settings, Weight, integrate, weighted};
use rasm_stats::Bounds;
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn integral<const N: usize>(integrand: impl Fn([f64; N]) -> f64, domain: Domain) -> Result<f64, Failure> {
    let result = integrate(
        |point| {
            let coords: [f64; N] = core::array::from_fn(|idx| point[idx]);
            DVector::from_element(1, integrand(coords))
        },
        [domain],
        Settings { .. },
        |value: &f64| value.abs(),
    )?;
    Ok(result.estimate[0])
}

fn moment(weight: Weight, power: i32, absolute: Option<StrictlyPositiveFinite>) -> Result<f64, Failure> {
    let result = weighted(|node| DVector::from_element(1, node.powi(power)), weight, Settings { absolute, .. }, |value: &f64| value.abs())?;
    Ok(result.estimate[0])
}

#[test]
fn box_integrals_match_closed_forms_multipart_and_dual_derivatives() -> Result<(), Failure> {
    let interval = |start, last| Bounds::try_new(RangeInclusive { start, last });
    assert_relative_eq!(integral(|[x]| x.sin(), Domain::Box(nev![interval(0.0, PI)?]))?, 2.0, max_relative = 1.0e-12);
    assert_relative_eq!(integral(|[x, y]| x * y, Domain::Box(nev![interval(0.0, 1.0)?, interval(0.0, 2.0)?]))?, 1.0, max_relative = 1.0e-12);

    let split = integrate(
        |point| DVector::from_element(1, point[0].sin()),
        [Domain::Box(nev![interval(0.0, FRAC_PI_2)?]), Domain::Box(nev![interval(FRAC_PI_2, PI)?])],
        Settings { .. },
        |value: &f64| value.abs(),
    )?;
    assert_relative_eq!(split.estimate[0], 2.0, max_relative = 1.0e-12);

    let param = Dual64::new(1.5, 1.0);
    let dual_integral =
        integrate(|point| DVector::from_element(1, (param * point[0]).exp()), [Domain::Box(nev![interval(0.0, 1.0)?])], Settings { .. }, |value: &Dual64| value.re.abs().max(value.eps.abs()))?;
    let expected_val = 1.5_f64.exp_m1() / 1.5;
    let expected_der = 0.5_f64.mul_add(1.5_f64.exp(), 1.0) / (1.5 * 1.5);
    assert_relative_eq!(dual_integral.estimate[0].re, expected_val, max_relative = 1.0e-12);
    assert_relative_eq!(dual_integral.estimate[0].eps, expected_der, max_relative = 1.0e-12);
    Ok(())
}

#[test]
fn triangle_integrals_scale_by_surface_area_including_degenerate_and_extreme_fbig_fallback() -> Result<(), Failure> {
    let plane = MatrixXx3::from_column_slice(&[0.0, 0.0, 1.0, 0.0, 0.0, 1.0]);
    let tilted = MatrixXx3::from_column_slice(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 1.0]);
    let degenerate = MatrixXx3::from_column_slice(&[0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 2.0, 2.0, 2.0]);
    assert_relative_eq!(integral(|[_, _]| 1.0, Domain::Triangle(plane.clone()))?, 0.5, max_relative = 1.0e-12);
    assert_relative_eq!(integral(|[x, _]| x, Domain::Triangle(plane))?, 1.0 / 6.0, max_relative = 1.0e-12);
    assert_relative_eq!(integral(|[_, _, _]| 1.0, Domain::Triangle(tilted))?, FRAC_1_SQRT_2, max_relative = 1.0e-12);
    assert_abs_diff_eq!(integral(|[_, _, _]| 1.0, Domain::Triangle(degenerate))?, 0.0, epsilon = 1.0e-15);

    let huge = MatrixXx3::from_column_slice(&[-1.0e308, 0.0, 1.0e308, 0.0, 0.0, 1.0e308]);
    let scaled = integral(|[_, _]| 1.0e-308, Domain::Triangle(huge))?;
    assert_relative_eq!(scaled, 1.0e308, max_relative = 1.0e-10);
    Ok(())
}

#[test]
fn spherical_integrals_match_closed_forms_including_antiparallel_negative_z() -> Result<(), Failure> {
    assert_relative_eq!(integral(|[_, _, _]| 1.0, Domain::Sphere)?, 2.0 * TAU, max_relative = 1.0e-12);
    assert_relative_eq!(integral(|[_, _, z]| z.powi(2), Domain::Sphere)?, 2.0 * TAU / 3.0, max_relative = 1.0e-12);
    assert_relative_eq!(integral(|[_, _, _]| 1.0, Domain::Hemisphere(Vector3::x_axis()))?, TAU, max_relative = 1.0e-12);
    assert_relative_eq!(integral(|[x, _, _]| x, Domain::Hemisphere(Vector3::x_axis()))?, PI, max_relative = 1.0e-12);
    assert_relative_eq!(integral(|[_, _, _]| 1.0, Domain::Hemisphere(-Vector3::z_axis()))?, TAU, max_relative = 1.0e-12);
    assert_relative_eq!(integral(|[_, _, z]| -z, Domain::Hemisphere(-Vector3::z_axis()))?, PI, max_relative = 1.0e-12);
    Ok(())
}

#[property_test]
fn hemisphere_integral_is_rotationally_invariant(#[strategy = 0.0_f64..TAU] azimuth: f64, #[strategy = -1.0_f64..=1.0] height: f64) {
    let radius = height.mul_add(-height, 1.0).sqrt();
    let axis = Unit::new_normalize(Vector3::new(radius * azimuth.cos(), radius * azimuth.sin(), height));
    let area = integral(|[_, _, _]| 1.0, Domain::Hemisphere(axis))?;
    let flux = integral(|[x, y, z]| axis.dot(&Vector3::new(x, y, z)), Domain::Hemisphere(axis))?;
    proptest::prop_assert!((area - TAU).abs() < 1.0e-10, "hemisphere area {area}");
    proptest::prop_assert!((flux - PI).abs() < 1.0e-10, "hemisphere cosine flux {flux}");
}

#[derive(Debug, Clone, Copy)]
enum WeightSpec {
    Jacobi { start: f64, last: f64, alpha: f64, beta: f64 },
    Laguerre { alpha: f64 },
    Hermite,
}

impl WeightSpec {
    fn build(self) -> Result<Weight, Failure> {
        match self {
            Self::Jacobi { start, last, alpha, beta } =>
                Ok(Weight::Jacobi { interval: Bounds::try_new(RangeInclusive { start, last })?, alpha: Exponent::try_new(alpha)?, beta: Exponent::try_new(beta)? }),
            Self::Laguerre { alpha } => Ok(Weight::Laguerre { alpha: Exponent::try_new(alpha)? }),
            Self::Hermite => Ok(Weight::Hermite),
        }
    }
}

#[rstest]
#[case::jacobi_zeroth(WeightSpec::Jacobi { start: 1.0, last: 5.0, alpha: 0.5, beta: -0.5 }, 0, TAU)]
#[case::jacobi_first(WeightSpec::Jacobi { start: 1.0, last: 5.0, alpha: 0.5, beta: -0.5 }, 1, 2.0 * TAU)]
#[case::laguerre_zeroth(WeightSpec::Laguerre { alpha: 0.5 }, 0, PI.sqrt() / 2.0)]
#[case::laguerre_first(WeightSpec::Laguerre { alpha: 0.5 }, 1, 3.0 * PI.sqrt() / 4.0)]
#[case::hermite_zeroth(WeightSpec::Hermite, 0, PI.sqrt())]
#[case::hermite_odd_zero(WeightSpec::Hermite, 1, 0.0)]
#[case::hermite_second(WeightSpec::Hermite, 2, PI.sqrt() / 2.0)]
fn weighted_quadrature_matches_exact_moments(#[case] spec: WeightSpec, #[case] power: i32, #[case] expected: f64) -> Result<(), Failure> {
    let absolute = (expected == 0.0).then_some(as_const!(StrictlyPositiveFinite, 1.0e-12));
    let found = moment(spec.build()?, power, absolute)?;
    assert_relative_eq!(found, expected, epsilon = 1.0e-12, max_relative = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::at_minus_one(-1.0, ExponentError::GreaterViolated)]
#[case::nan(f64::NAN, ExponentError::FiniteViolated)]
fn exponent_refuses_nonintegrable_weight(#[case] value: f64, #[case] expected: ExponentError) {
    assert_eq!(Exponent::try_new(value), Err(expected), "exponent {value}");
}

#[test]
fn exponent_accepts_the_first_float_above_the_integrability_limit() -> Result<(), Failure> {
    let value = (-1.0_f64).next_up();
    assert_eq!(Exponent::try_new(value)?.into_inner(), value);
    Ok(())
}

#[test]
fn integrate_refuses_non_finite_triangle_integrand_mismatch_and_non_convergence() -> Result<(), Failure> {
    let bad_tri = MatrixXx3::from_column_slice(&[f64::NAN, 0.0, 1.0, 0.0, 0.0, 1.0]);
    let tri_outcome = integrate(|_| DVector::from_element(1, 1.0), [Domain::Triangle(bad_tri)], Settings { .. }, |value: &f64| value.abs());
    assert_matches!(tri_outcome, Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Site { .. })), "non-finite vertex refused");

    let interval = Bounds::try_new(RangeInclusive { start: 0.0, last: 1.0 })?;
    let nan_integrand = integrate(|_| DVector::from_element(1, f64::NAN), [Domain::Box(nev![interval])], Settings { .. }, |value: &f64| value.abs());
    assert_matches!(nan_integrand, Err(errors) if errors.iter().any(AnalysisError::is_function), "non-finite integrand refused");

    let varying_shape = integrate(|point| DVector::from_element(1 + usize::from(point[0] >= 0.5), 1.0), [Domain::Box(nev![interval])], Settings { .. }, |value: &f64| value.abs());
    assert_matches!(varying_shape, Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Shape { input: Input::Integrand, expected: 2, found: 1 })), "mismatched output vector length refused");

    let tight = Settings { degree: const { NonZero::new(2).unwrap() }, relative: as_const!(StrictlyPositiveFinite, 1.0e-14), limit: NonZero::<usize>::MIN, .. };
    let non_convergent = integrate(|point| DVector::from_element(1, (point[0] - 0.314_159).abs()), [Domain::Box(nev![interval])], tight, |value: &f64| value.abs());
    assert_matches!(non_convergent, Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Integral { .. })), "exceeded subdivision limit refused");
    Ok(())
}
