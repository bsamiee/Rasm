use core::f64::consts::TAU;
use core::num::NonZero;
use core::panic::Location;
use core::range::RangeInclusive;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use nalgebra::{DMatrixView, DVector};
use ndarray::{Array2, aview1};
use nonempty_collections::nev;
use proptest::property_test;
use proptest::strategy::Just;
use rasm_numerical_analysis::AnalysisError;
use rasm_numerical_analysis::errors::Placement;
use rasm_numerical_analysis::roots::SearchControl;
use rasm_numerical_analysis::splines::{Extrapolation, GridAxis, Method, Reading, Spline};
use rstest::rstest;
use strict_num::NormalizedF64;

use crate::{Failure, observations};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn read(spline: &Spline, reading: Reading, at: &[f64], extrapolation: Extrapolation) -> Result<DVector<f64>, Failure> {
    Ok(spline.evaluate(DMatrixView::from_slice(at, 1, at.len()), &[reading], extrapolation)?)
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn spline_through(sites: &[f64], values: &[f64], method: Method) -> Result<Spline, Failure> { Ok(Spline::curve(&observations(sites, values, None)?, method, None, SearchControl::default())?) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CURVES]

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
    assert_abs_diff_eq!(found.as_slice(), middles.as_slice(), epsilon = 1.0e-12);
    assert_abs_diff_eq!(read(&spline, Reading::Derivative(NonZero::<u8>::MIN), &[1.0], Extrapolation::Refuse)?[0], slope, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn gcv_auto_smoothing_periodic_extrapolation_and_derivative_crossings_work() -> Result<(), Failure> {
    let sites: Vec<f64> = (0..12).map(|idx| f64::from(idx) * 0.5).collect();
    let values: Vec<f64> = sites.iter().map(|&x| (x * 0.7).sin()).collect();
    let gcv_spline = spline_through(&sites, &values, Method::Gcv)?;
    let axis = &gcv_spline.axes[0];
    assert!(axis.freedom.is_some_and(|freedom| freedom > 1.0 && freedom <= 12.0), "GCV computes finite degrees of freedom");
    assert_abs_diff_eq!(read(&gcv_spline, Reading::Value, &[2.25], Extrapolation::Refuse)?[0], (2.25_f64 * 0.7).sin(), epsilon = 5.0e-2);

    let auto_spline = spline_through(&[0.0, 1.0, 2.0], &[0.0, 1.0, 0.0], Method::Smoothing(None))?;
    assert_abs_diff_eq!(read(&auto_spline, Reading::Value, &[0.0, 1.0, 2.0], Extrapolation::Refuse)?.as_slice(), [1.0 / 6.0, 2.0 / 3.0, 1.0 / 6.0].as_slice(), epsilon = 1.0e-12);

    let p_sites: Vec<f64> = (0..12).map(|idx| f64::from(idx) * TAU / 12.0).collect();
    let p_vals: Vec<f64> = p_sites.iter().map(|&x| x.sin()).collect();
    let obs = observations(&p_sites, &p_vals, None)?;
    let periodic = Spline::curve(&obs, Method::Smoothing(Some(NormalizedF64::ONE)), Some(TAU), SearchControl::default())?;
    let wrapped = read(&periodic, Reading::Value, &[0.8, 2.0_f64.mul_add(TAU, 0.8), 0.8 - TAU], Extrapolation::Refuse)?;
    let &[base, positive, negative] = wrapped.as_slice().as_array().ok_or(Location::caller())?;
    assert_abs_diff_eq!(base, 0.8_f64.sin(), epsilon = 1.0e-3);
    assert_abs_diff_eq!([positive, negative], [base; 2], epsilon = 1.0e-12);

    let cubic_sites = [-2.0, -1.0, 0.0, 1.0, 2.0];
    let cubic_vals = cubic_sites.map(|x: f64| (-3.0_f64).mul_add(x, x.powi(3)));
    let cubic = spline_through(&cubic_sites, &cubic_vals, Method::Smoothing(Some(NormalizedF64::ONE)))?;
    let extrema = cubic.crossings(0.0, 1)?;
    assert_abs_diff_eq!(extrema[..], [-(7.0_f64.sqrt()) / 3.0, 7.0_f64.sqrt() / 3.0][..], epsilon = 1.0e-10);
    let inflection = cubic.crossings(0.0, 2)?;
    assert_eq!(inflection.len(), 3, "natural cubic spline has zero second derivative at both ends and inflection at 0");
    assert_abs_diff_eq!(inflection.as_slice(), [-2.0, 0.0, 2.0].as_slice(), epsilon = 1.0e-10);
    Ok(())
}

#[property_test]
fn monotone_spline_through_rising_and_plateau_data_stays_monotone_with_exact_cubic_calculus(
    #[strategy = proptest::collection::vec((0.2_f64..2.0, proptest::prop_oneof![Just(0.0), 0.1_f64..3.0]), 1..8)] steps: Vec<(f64, f64)>,
) {
    let knots = steps.into_iter().scan((0.0, 1.0), |(site, value), (width, rise)| {
        *site += width;
        *value += rise;
        Some((*site, *value))
    });
    let (sites, values): (Vec<_>, Vec<_>) = iter::once((0.0, 1.0)).chain(knots).unzip();
    let spline = spline_through(&sites, &values, Method::Monotone)?;
    let at_breaks = read(&spline, Reading::Value, &sites, Extrapolation::Refuse)?;
    proptest::prop_assert_eq!(at_breaks.len(), values.len());
    proptest::prop_assert!(iter::zip(at_breaks.iter(), &values).all(|(found, value)| (found - value).abs() <= 1.0e-12), "passes through all knots");
    let dense = Vec::from_iter(sites.array_windows().flat_map(|&[start, last]| (0..16).map(move |step| start + (last - start) * f64::from(step) / 16.0)).chain(sites.last().copied()));
    let traced = read(&spline, Reading::Value, &dense, Extrapolation::Refuse)?;
    proptest::prop_assert!(traced.as_slice().array_windows().all(|&[before, after]| after >= before - 1.0e-12), "monotone non-decreasing across rising and flat segments");
    sites.array_windows().try_for_each(|&[start, last]| {
        let (middle, step) = (f64::midpoint(start, last), (last - start) / 8.0);
        let probes = [2.0_f64.mul_add(-step, middle), middle - step, middle, middle + step, 2.0_f64.mul_add(step, middle), start, last];
        let sampled = read(&spline, Reading::Value, &probes, Extrapolation::Refuse)?;
        let &[far_left, left, centre, right, far_right, low, high] = sampled.as_slice().as_array().ok_or(Location::caller()).map_err(Failure::from)?;
        let stencil = 8.0_f64.mul_add(right - left, far_left - far_right) / (12.0 * step);
        let slope = read(&spline, Reading::Derivative(NonZero::<u8>::MIN), &[middle], Extrapolation::Refuse)?[0];
        proptest::prop_assert!((slope - stencil).abs() <= 1.0e-8 * stencil.abs().max(1.0), "exact cubic derivative matches 5-point stencil");
        let simpson = (last - start) / 6.0 * 4.0_f64.mul_add(centre, low + high);
        let area = read(&spline, Reading::Integral(RangeInclusive { start, last }), &[middle], Extrapolation::Refuse)?[0];
        proptest::prop_assert!((area - simpson).abs() <= 1.0e-10 * simpson.abs().max(1.0), "exact cubic integral matches Simpson rule");
        Ok(())
    })?;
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
    let unordered = observations(&[0.0, 2.0, 1.0], &[0.0, 1.0, 2.0], None)?;
    assert_matches!(
        Spline::curve(&unordered, Method::Monotone, None, SearchControl::default()),
        Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Site { placement: Placement::Unordered, .. })),
        "unordered sites refused",
    );
    let ordered = observations(&[0.0, 1.0, 3.0], &[0.0, 1.0, 0.0], None)?;
    assert_matches!(
        Spline::curve(&ordered, Method::Monotone, Some(3.0), SearchControl::default()),
        Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Period { .. })),
        "span reaching period refused",
    );
    let bad_weights = observations(&[0.0, 1.0], &[0.0, 1.0], Some(&[1.0, -1.0]));
    assert_matches!(bad_weights, Err(Failure::Many(errors)) if errors.iter().any(|err| matches!(err, AnalysisError::Weight { point: 1, .. })), "negative weight refused");
    let spline = Spline::curve(&ordered, Method::Monotone, None, SearchControl::default())?;
    assert_matches!(
        spline.evaluate(DMatrixView::from_slice(&[4.0], 1, 1), &[Reading::Value], Extrapolation::Refuse),
        Err(errors) if errors.iter().any(|err| matches!(err, AnalysisError::Outside { dimension: 0, at: 4.0 })),
        "Extrapolation::Refuse rejects out-of-span evaluation",
    );
    Ok(())
}

// --- [GRID_SURFACES]

#[test]
fn two_dimensional_grid_spline_reproduces_bilinear_surface_derivatives_and_integral() -> Result<(), Failure> {
    let x_sites = aview1(&[0.0, 1.0, 2.0, 3.0]);
    let y_sites = aview1(&[0.0, 1.0, 2.0]);
    let bilinear = |x: f64, y: f64| (2.0 - y).mul_add(x, 3.0_f64.mul_add(y, 1.0));
    let values = Array2::from_shape_fn((x_sites.len(), y_sites.len()), |(row, col)| bilinear(x_sites[row], y_sites[col]));
    let interpolate = |sites| GridAxis { sites, method: Method::Smoothing(Some(NormalizedF64::ONE)), .. };
    let axes = nev![interpolate(x_sites), interpolate(y_sites)];
    let surface = Spline::grid(axes.as_nonempty_slice(), values.view(), SearchControl::default())?;
    let probe = DMatrixView::from_slice(&[1.5, 1.25], 2, 1);
    let value = surface.evaluate(probe, &[Reading::Value, Reading::Value], Extrapolation::Refuse)?[0];
    assert_abs_diff_eq!(value, bilinear(1.5, 1.25), epsilon = 1.0e-11);
    let dx = surface.evaluate(probe, &[Reading::Derivative(NonZero::<u8>::MIN), Reading::Value], Extrapolation::Refuse)?[0];
    assert_abs_diff_eq!(dx, 2.0 - 1.25, epsilon = 1.0e-11);
    let area = surface.evaluate(probe, &[Reading::Integral(RangeInclusive { start: 0.0, last: 2.0 }); 2], Extrapolation::Refuse)?[0];
    assert_abs_diff_eq!(area, 20.0, epsilon = 1.0e-11);
    Ok(())
}
