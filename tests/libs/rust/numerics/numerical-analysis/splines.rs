use core::f64::consts::TAU;
use core::num::NonZero;
use core::range::RangeInclusive;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use nalgebra::{DMatrix, DVector};
use ndarray::{Array1, Array2};
use nonempty_collections::nev;
use proptest::property_test;
use proptest::strategy::Just;
use rasm_numerical_analysis::{AnalysisError, Extrapolation, GridAxis, Method, Observations, Placement, Reading, Spline, SplineAxis, crossings, curve, evaluate, grid};
use rstest::rstest;
use strict_num::NormalizedF64;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn spline_through(sites: &[f64], values: &[f64], method: Method) -> Result<Spline, Failure> {
    let row = |entries: &[f64]| DMatrix::from_row_slice(1, entries.len(), entries);
    Ok(curve(&Observations::new(row(sites), row(values), None)?, method, None, (None, None))?)
}

fn read(spline: &Spline, reading: Reading, at: &[f64], extrapolation: Extrapolation) -> Result<Vec<f64>, Failure> {
    Ok(evaluate(spline, DMatrix::from_row_slice(1, at.len(), at).as_view(), &[reading], extrapolation)?.iter().copied().collect())
}

#[rstest]
#[case::weighted_hermite_interpolant(Method::Monotone, [0.0, 1.0, 5.0], [71.0 / 168.0, 223.0 / 84.0], 9.0 / 7.0)]
#[case::natural_interpolating_spline(Method::Smoothing(Some(NormalizedF64::ONE)), [0.0, 1.0, 0.0], [19.0 / 32.0, 7.0 / 8.0], 0.5)]
fn spline_through_three_points_matches_its_hand_worked_midpoints_and_knot_slope(
    #[case] method: Method,
    #[case] values: [f64; 3],
    #[case] middles: [f64; 2],
    #[case] slope: f64,
) -> Result<(), Failure> {
    let spline = spline_through(&[0.0, 1.0, 3.0], &values, method)?;
    let found = read(&spline, Reading::Value, &[0.5, 2.0], Extrapolation::Refuse)?;
    assert_eq!(found.len(), 2, "one reading per site");
    assert_abs_diff_eq!(found[..], middles[..], epsilon = 1.0e-12);
    assert_abs_diff_eq!(read(&spline, Reading::Derivative(NonZero::<u8>::MIN), &[1.0], Extrapolation::Refuse)?[0], slope, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn two_dimensional_grid_spline_reproduces_bilinear_surface_derivatives_and_integral() -> Result<(), Failure> {
    let x_sites = Array1::from_vec(vec![0.0, 1.0, 2.0, 3.0]);
    let y_sites = Array1::from_vec(vec![0.0, 1.0, 2.0]);
    let bilinear = |x: f64, y: f64| (2.0 - y).mul_add(x, 3.0_f64.mul_add(y, 1.0));
    let values = Array2::from_shape_fn((x_sites.len(), y_sites.len()), |(row, col)| bilinear(x_sites[row], y_sites[col]));
    let axes =
        nev![GridAxis { sites: x_sites.view(), method: Method::Smoothing(Some(NormalizedF64::ONE)), .. }, GridAxis { sites: y_sites.view(), method: Method::Smoothing(Some(NormalizedF64::ONE)), .. },];
    let surface = grid(axes.as_nonempty_slice(), values.view(), (None, None))?;
    let probe = DMatrix::from_column_slice(2, 1, &[1.5, 1.25]);
    let value = evaluate(&surface, probe.as_view(), &[Reading::Value, Reading::Value], Extrapolation::Refuse)?[0];
    assert_abs_diff_eq!(value, bilinear(1.5, 1.25), epsilon = 1.0e-11);
    let dx = evaluate(&surface, probe.as_view(), &[Reading::Derivative(NonZero::<u8>::MIN), Reading::Value], Extrapolation::Refuse)?[0];
    assert_abs_diff_eq!(dx, 2.0 - 1.25, epsilon = 1.0e-11);
    let area =
        evaluate(&surface, probe.as_view(), &[Reading::Integral(RangeInclusive { start: 0.0, last: 2.0 }), Reading::Integral(RangeInclusive { start: 0.0, last: 2.0 })], Extrapolation::Refuse)?[0];
    assert_abs_diff_eq!(area, 20.0, epsilon = 1.0e-11);
    Ok(())
}

#[test]
fn gcv_auto_smoothing_periodic_extrapolation_and_derivative_crossings_work() -> Result<(), Failure> {
    let sites: Vec<f64> = (0..12).map(|idx| f64::from(idx) * 0.5).collect();
    let values: Vec<f64> = sites.iter().map(|&x| (x * 0.7).sin()).collect();
    let gcv_spline = spline_through(&sites, &values, Method::Gcv)?;
    let axis = &<Spline as AsRef<[SplineAxis]>>::as_ref(&gcv_spline)[0];
    assert!(axis.freedom.is_some_and(|freedom| freedom > 1.0 && freedom <= 12.0), "GCV computes finite degrees of freedom");
    assert_abs_diff_eq!(read(&gcv_spline, Reading::Value, &[2.25], Extrapolation::Refuse)?[0], (2.25_f64 * 0.7).sin(), epsilon = 5.0e-2);

    let auto_spline = spline_through(&[0.0, 1.0, 2.0], &[0.0, 1.0, 0.0], Method::Smoothing(None))?;
    assert_abs_diff_eq!(read(&auto_spline, Reading::Value, &[0.0, 1.0, 2.0], Extrapolation::Refuse)?[..], [1.0 / 6.0, 2.0 / 3.0, 1.0 / 6.0][..], epsilon = 1.0e-12);

    let period = TAU;
    let p_sites: Vec<f64> = (0..12).map(|idx| f64::from(idx) * period / 12.0).collect();
    let p_vals: Vec<f64> = p_sites.iter().map(|&x| x.sin()).collect();
    let obs = Observations::new(DMatrix::from_row_slice(1, p_sites.len(), &p_sites), DMatrix::from_row_slice(1, p_vals.len(), &p_vals), None)?;
    let periodic = curve(&obs, Method::Smoothing(Some(NormalizedF64::ONE)), Some(period), (None, None))?;
    let base = read(&periodic, Reading::Value, &[0.8], Extrapolation::Refuse)?[0];
    let wrapped = read(&periodic, Reading::Value, &[2.0_f64.mul_add(period, 0.8)], Extrapolation::Refuse)?[0];
    let neg_wrapped = read(&periodic, Reading::Value, &[0.8 - period], Extrapolation::Refuse)?[0];
    assert_abs_diff_eq!(base, 0.8_f64.sin(), epsilon = 1.0e-3);
    assert_abs_diff_eq!(wrapped, base, epsilon = 1.0e-12);
    assert_abs_diff_eq!(neg_wrapped, base, epsilon = 1.0e-12);

    let cubic_sites = [-2.0, -1.0, 0.0, 1.0, 2.0];
    let cubic_vals = cubic_sites.map(|x: f64| (-3.0_f64).mul_add(x, x.powi(3)));
    let cubic = spline_through(&cubic_sites, &cubic_vals, Method::Smoothing(Some(NormalizedF64::ONE)))?;
    let extrema = crossings(&cubic, 0.0, 1)?;
    assert_abs_diff_eq!(extrema[..], [-(7.0_f64.sqrt()) / 3.0, 7.0_f64.sqrt() / 3.0][..], epsilon = 1.0e-10);
    let inflection = crossings(&cubic, 0.0, 2)?;
    assert_eq!(inflection.len(), 3, "natural cubic spline has zero second derivative at both ends and inflection at 0");
    assert_abs_diff_eq!(inflection[0], -2.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(inflection[1], 0.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(inflection[2], 2.0, epsilon = 1.0e-10);
    Ok(())
}

#[rstest]
#[case::clamp_holds_boundary(Extrapolation::Clamp, 4.0, 0.0)]
#[case::linear_extends_by_boundary_slope(Extrapolation::Linear, 12.0, 4.0)]
#[case::cubic_evaluates_end_polynomial(Extrapolation::Cubic, 10.0, 0.0)]
fn extrapolation_modes_follow_contract_outside_span(#[case] mode: Extrapolation, #[case] expected_val: f64, #[case] expected_slope: f64) -> Result<(), Failure> {
    let spline = spline_through(&[0.0, 1.0, 2.0], &[0.0, 1.0, 4.0], Method::Monotone)?;
    assert_abs_diff_eq!(read(&spline, Reading::Value, &[4.0], mode)?[0], expected_val, epsilon = 1.0e-12);
    assert_abs_diff_eq!(read(&spline, Reading::Derivative(NonZero::<u8>::MIN), &[4.0], mode)?[0], expected_slope, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn spline_refuses_unordered_sites_bad_period_invalid_weights_and_outside_sites() -> Result<(), Failure> {
    let unordered = Observations::new(DMatrix::from_row_slice(1, 3, &[0.0, 2.0, 1.0]), DMatrix::from_row_slice(1, 3, &[0.0, 1.0, 2.0]), None)?;
    assert_matches!(
        curve(&unordered, Method::Monotone, None, (None, None)),
        Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Site { placement: Placement::Unordered, .. })),
        "unordered sites refused",
    );
    let ordered = Observations::new(DMatrix::from_row_slice(1, 3, &[0.0, 1.0, 3.0]), DMatrix::from_row_slice(1, 3, &[0.0, 1.0, 0.0]), None)?;
    assert_matches!(
        curve(&ordered, Method::Monotone, Some(3.0), (None, None)),
        Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Period { .. })),
        "span reaching period refused",
    );
    let bad_weights = Observations::new(DMatrix::from_row_slice(1, 2, &[0.0, 1.0]), DMatrix::from_row_slice(1, 2, &[0.0, 1.0]), Some(DVector::from_vec(vec![1.0, -1.0])));
    assert_matches!(bad_weights, Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Weight { point: 1, .. })), "negative weight refused");
    let spline = curve(&ordered, Method::Monotone, None, (None, None))?;
    assert_matches!(
        evaluate(&spline, DMatrix::from_row_slice(1, 1, &[4.0]).as_view(), &[Reading::Value], Extrapolation::Refuse),
        Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Outside { dimension: 0, at: 4.0 })),
        "Extrapolation::Refuse rejects out-of-span evaluation",
    );
    Ok(())
}

#[property_test]
fn monotone_spline_through_rising_and_plateau_data_stays_monotone_with_exact_cubic_calculus(
    #[strategy = proptest::collection::vec((0.2_f64..2.0, proptest::prop_oneof![Just(0.0), 0.1_f64..3.0]), 1..8)] steps: Vec<(f64, f64)>,
) {
    let sites = Vec::from_iter(iter::once(0.0).chain(steps.iter().scan(0.0, |held, (width, _)| {
        *held += width;
        Some(*held)
    })));
    let values = Vec::from_iter(iter::once(1.0).chain(steps.iter().scan(1.0, |held, (_, rise)| {
        *held += rise;
        Some(*held)
    })));
    let spline = spline_through(&sites, &values, Method::Monotone)?;
    let at_breaks = read(&spline, Reading::Value, &sites, Extrapolation::Refuse)?;
    proptest::prop_assert_eq!(at_breaks.len(), values.len());
    proptest::prop_assert!(iter::zip(&at_breaks, &values).all(|(found, value)| (found - value).abs() <= 1.0e-12), "passes through all knots");
    let dense = Vec::from_iter(sites.array_windows().flat_map(|&[start, last]| (0..16).map(move |step| start + (last - start) * f64::from(step) / 16.0)).chain(sites.last().copied()));
    let traced = read(&spline, Reading::Value, &dense, Extrapolation::Refuse)?;
    proptest::prop_assert!(traced.array_windows().all(|[before, after]| *after >= *before - 1.0e-12), "monotone non-decreasing across rising and flat segments");
    for &[start, last] in sites.array_windows() {
        let (middle, step) = (f64::midpoint(start, last), (last - start) / 8.0);
        let probes = [2.0_f64.mul_add(-step, middle), middle - step, middle, middle + step, 2.0_f64.mul_add(step, middle), start, last];
        let sampled = read(&spline, Reading::Value, &probes, Extrapolation::Refuse)?;
        let (far_left, left, centre, right, far_right, low, high) = (sampled[0], sampled[1], sampled[2], sampled[3], sampled[4], sampled[5], sampled[6]);
        let stencil = 8.0_f64.mul_add(right - left, far_left - far_right) / (12.0 * step);
        let slope = read(&spline, Reading::Derivative(NonZero::<u8>::MIN), &[middle], Extrapolation::Refuse)?[0];
        proptest::prop_assert!((slope - stencil).abs() <= 1.0e-8 * stencil.abs().max(1.0), "exact cubic derivative matches 5-point stencil");
        let simpson = (last - start) / 6.0 * 4.0_f64.mul_add(centre, low + high);
        let area = read(&spline, Reading::Integral(RangeInclusive { start, last }), &[middle], Extrapolation::Refuse)?[0];
        proptest::prop_assert!((area - simpson).abs() <= 1.0e-10 * simpson.abs().max(1.0), "exact cubic integral matches Simpson rule");
    }
}

#[test]
fn monotone_spline_prevents_overshoot_on_oscillating_peaks() -> Result<(), Failure> {
    let sites = [0.0, 1.0, 2.0, 3.0, 4.0];
    let values = [0.0, 1.0, 0.0, 1.0, 0.0];
    let spline = spline_through(&sites, &values, Method::Monotone)?;
    let probes: Vec<f64> = (0..=80).map(|idx| f64::from(idx) * 0.05).collect();
    let traced = read(&spline, Reading::Value, &probes, Extrapolation::Refuse)?;
    assert!(traced.iter().all(|&val| (-1.0e-12..=1.0 + 1.0e-12).contains(&val)), "Fritsch-Carlson stays bounded in [0, 1]");
    Ok(())
}
