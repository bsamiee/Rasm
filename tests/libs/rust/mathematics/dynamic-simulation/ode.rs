use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use diffsol::{DiffsolError, NalgebraContext, NalgebraMat, NalgebraVec, OdeBuilder, OdeEquationsAdjoint, OdeEquationsImplicitAdjoint, OdeSolverProblem};
use nalgebra::DMatrix;
use nonempty_collections::NEVec;
use rasm_dynamic_simulation::ode::{self, Method};
use rasm_dynamic_simulation::{DynamicsError, Grid, Stop, Trajectory};
use rstest::rstest;
use uom::si::f64::Time;
use uom::si::time::second;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

pub(super) fn grid(instants: impl IntoIterator<Item = f64>) -> Result<Grid, Failure> {
    Grid::try_new(NEVec::try_from_vec(instants.into_iter().map(Time::new::<second>).collect()).ok_or(Failure::EmptyGrid)?).map_err(Failure::from)
}

fn root_adjoint_problem(
    integrate_out: bool,
) -> Result<OdeSolverProblem<impl OdeEquationsImplicitAdjoint<M = NalgebraMat<f64>, V = NalgebraVec<f64>, T = f64, C = NalgebraContext> + OdeEquationsAdjoint>, DiffsolError> {
    root_builder()
        .integrate_out(integrate_out)
        .out_rtol(1.0e-9)
        .out_atol([1.0e-10])
        .param_rtol(1.0e-10)
        .param_atol([1.0e-10])
        .rhs_adjoint_implicit(|_, parameters, _, output| output[0] = parameters[0], zero_derivative, zero_derivative, |_, _, _, direction, output| output[0] = -direction[0])
        .init_adjoint(|_, _, output| output[0] = 3.0, |_, _, _, output| output[0] = 0.0, 1)
        .out_adjoint_implicit(
            |state, _, _, output| output[0] = state[0],
            |_, _, _, direction, output| output[0] = direction[0],
            |_, _, _, direction, output| output[0] = -direction[0],
            zero_derivative,
            1,
        )
        .root_adjoint_implicit(root, zero_derivative, zero_derivative, zero_derivative, 1)
        .build()
}

fn root_builder() -> OdeBuilder<NalgebraMat<f64>> { OdeBuilder::new().p([2.0]).rtol(1.0e-9).atol([1.0e-10]) }

fn root(_: &[f64], _: &[f64], instant: f64, output: &mut [f64]) { output[0] = instant - 0.75; }

fn zero_derivative(_: &[f64], _: &[f64], _: f64, _: &[f64], output: &mut [f64]) { output[0] = 0.0; }

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::decreasing(&[1.0, 0.0], &[1])]
#[case::duplicate(&[0.0, 1.0, 1.0], &[2])]
#[case::nan_first(&[f64::NAN, 1.0], &[0])]
#[case::nan_later(&[0.0, f64::NAN], &[1])]
#[case::infinite_first(&[f64::NEG_INFINITY, 0.0], &[0])]
#[case::infinite_later(&[0.0, f64::INFINITY], &[1])]
#[case::multiple(&[1.0, 0.0, 0.0, 2.0], &[1, 2])]
fn grid_reports_every_invalid_instant(#[case] instants: &[f64], #[case] indices: &[usize]) {
    assert_matches!(grid(instants.iter().copied()), Err(Failure::Dynamics(DynamicsError::Instants { instants })) if instants.iter().map(|(index, _)| *index).eq(indices.iter().copied()));
}

#[rstest]
#[case::between([0.0, 0.25, 1.0], &[0.0, 0.25, 0.75])]
#[case::on_grid([0.0, 0.75, 1.0], &[0.0, 0.75])]
fn root_truncates_trajectory_and_forward_sensitivities(#[case] samples: [f64; 3], #[case] expected_times: &[f64]) -> Result<(), Failure> {
    let problem = root_builder()
        .rhs_sens_implicit(|_, parameters, _, output| output[0] = parameters[0], zero_derivative, |_, _, _, direction, output| output[0] = direction[0])
        .init_sens(|_, _, output| output[0] = 3.0, |_, _, _, output| output[0] = 0.0, 1)
        .root_sens_implicit(root, zero_derivative, zero_derivative, 1)
        .build()?;
    let grid = grid(samples)?;
    let trajectory = ode::trajectory(&problem, Method::Bdf, &grid)?;
    let (forward, sensitivities) = ode::sensitivities(&problem, Method::Bdf, &grid)?;
    [&trajectory, &forward].into_iter().for_each(|Trajectory { times, values, stop }| {
        assert_eq!(*stop, Some(Stop::Root { function: 0 }));
        assert_eq!(times.len(), expected_times.len());
        assert_eq!(values.shape(), (1, expected_times.len()));
        iter::zip(iter::zip(times, values.iter()), expected_times).for_each(|((time, &value), &instant)| {
            assert_abs_diff_eq!(time.get::<second>(), instant, epsilon = 1.0e-9);
            assert_abs_diff_eq!(value, 2.0_f64.mul_add(instant, 3.0), epsilon = 1.0e-8);
        });
    });
    assert_eq!(sensitivities.len(), 1);
    assert_eq!(sensitivities[0].shape(), (1, expected_times.len()));
    iter::zip(sensitivities[0].iter(), expected_times).for_each(|(&sensitivity, &instant)| assert_abs_diff_eq!(sensitivity, instant, epsilon = 1.0e-7));
    Ok(())
}

#[test]
fn first_nonfinite_output_reports_its_evaluation_time() -> Result<(), Failure> {
    let problem = OdeBuilder::<NalgebraMat<f64>>::new()
        .rhs_implicit(|_, _, _, output| output[0] = 1.0, zero_derivative)
        .init(|_, _, output| output[0] = 0.0, 1)
        .out_implicit(
            |state, _, instant, output| {
                output[0] = match instant {
                    ..0.5 => state[0],
                    _ => f64::NAN,
                };
            },
            |_, _, _, direction, output| output[0] = direction[0],
            1,
        )
        .build()?;
    let result = ode::trajectory(&problem, Method::Bdf, &grid([0.0, 0.25, 0.5, 1.0])?);
    assert_matches!(result, Err(DynamicsError::Diverged { time: Some(time) }) if time == Time::new::<second>(0.5));
    Ok(())
}

#[rstest]
#[case::between([0.0, 0.25, 1.0], &[0.0, 0.0, 1.0])]
#[case::on_grid([0.0, 0.75, 1.0], &[0.0, 1.0])]
fn gradient_records_root_instant_and_cotangent(#[case] samples: [f64; 3], #[case] weights: &[f64]) -> Result<(), Failure> {
    let problem = root_adjoint_problem(false)?;
    let (trajectory, derivative) = ode::gradient(&problem, Method::Bdf, &grid(samples)?, Some(8), |trajectory| {
        assert_eq!(trajectory.values.ncols(), weights.len(), "no sample may be lost or duplicated at root instant=0.75");
        vec![DMatrix::from_row_slice(1, weights.len(), weights)]
    })?;
    let last = weights.len() - 1;
    assert_eq!(trajectory.stop, Some(Stop::Root { function: 0 }));
    assert_abs_diff_eq!(trajectory.times[last].get::<second>(), 0.75, epsilon = 1.0e-9);
    assert_abs_diff_eq!(trajectory.values[(0, last)], 4.5, epsilon = 1.0e-8);
    assert_abs_diff_eq!(derivative[(0, 0)], 0.75, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn integrated_objective_records_accumulation_and_derivative_at_root() -> Result<(), Failure> {
    let problem = root_adjoint_problem(true)?;
    let (trajectory, gradient) = ode::gradient(&problem, Method::Bdf, &grid([0.0, 0.25, 1.0])?, Some(8), |_| Vec::new())?;
    assert_eq!(trajectory.stop, Some(Stop::Root { function: 0 }));
    assert_eq!(trajectory.values.shape(), (1, 3));
    assert_abs_diff_eq!(trajectory.times[2].get::<second>(), 0.75, epsilon = 1.0e-9);
    assert_abs_diff_eq!(trajectory.values[(0, 2)], 2.8125, epsilon = 1.0e-6);
    assert_abs_diff_eq!(gradient[(0, 0)], 0.28125, epsilon = 1.0e-6);
    Ok(())
}
