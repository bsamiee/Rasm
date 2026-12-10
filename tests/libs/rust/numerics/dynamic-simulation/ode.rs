use approx::assert_abs_diff_eq;
use diffsol::{NalgebraContext, NalgebraMat, NalgebraVec, OdeBuilder, OdeEquationsAdjoint, OdeEquationsImplicitAdjoint, OdeSolverProblem};
use nalgebra::DMatrix;
use rasm_dynamic_simulation::Stop;
use rasm_dynamic_simulation::ode::{self, Method};
use uom::si::f64::Time;
use uom::si::time::second;

use crate::{Failure, grid};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn root_adjoint_problem(
    integrate_out: bool,
) -> Result<OdeSolverProblem<impl OdeEquationsImplicitAdjoint<M = NalgebraMat<f64>, V = NalgebraVec<f64>, T = f64, C = NalgebraContext> + OdeEquationsAdjoint>, Failure> {
    Ok(OdeBuilder::<NalgebraMat<f64>>::new()
        .integrate_out(integrate_out)
        .out_rtol(1.0e-9)
        .out_atol([1.0e-10])
        .p([2.0])
        .param_rtol(1.0e-10)
        .param_atol([1.0e-10])
        .rtol(1.0e-9)
        .atol([1.0e-10])
        .rhs_adjoint_implicit(
            |_, parameters, _, output| output[0] = parameters[0],
            |_, _, _, _, output| output[0] = 0.0,
            |_, _, _, _, output| output[0] = 0.0,
            |_, _, _, direction, output| output[0] = -direction[0],
        )
        .init_adjoint(|_, _, output| output[0] = 3.0, |_, _, _, output| output[0] = 0.0, 1)
        .out_adjoint_implicit(
            |state, _, _, output| output[0] = state[0],
            |_, _, _, direction, output| output[0] = direction[0],
            |_, _, _, direction, output| output[0] = -direction[0],
            |_, _, _, _, output| output[0] = 0.0,
            1,
        )
        .root_adjoint_implicit(|_, _, instant, output| output[0] = instant - 0.75, |_, _, _, _, output| output[0] = 0.0, |_, _, _, _, output| output[0] = 0.0, |_, _, _, _, output| output[0] = 0.0, 1)
        .build()?)
}

#[rstest::rstest]
#[case::between(&[0.0, 0.25, 1.0], &[0.0, 0.0, 1.0])]
#[case::on_grid(&[0.0, 0.75, 1.0], &[0.0, 1.0])]
fn gradient_records_root_instant_and_cotangent(#[case] samples: &[f64], #[case] weights: &[f64]) -> Result<(), Failure> {
    let problem = root_adjoint_problem(false)?;
    let grid = grid(samples)?;
    let (trajectory, derivative) = ode::gradient(&problem, Method::Bdf, &grid, Some(8), |trajectory| {
        let values: &DMatrix<f64> = trajectory.as_ref();
        assert_eq!(values.ncols(), weights.len(), "no sample may be lost or duplicated at root instant=0.75");
        vec![DMatrix::from_row_slice(1, weights.len(), weights)]
    })?;
    let times: &[Time] = trajectory.as_ref();
    let values: &DMatrix<f64> = trajectory.as_ref();
    let stop: &Option<Stop> = trajectory.as_ref();
    assert_eq!(*stop, Some(Stop::Root { function: 0 }));
    assert_abs_diff_eq!(times[weights.len() - 1].get::<second>(), 0.75, epsilon = 1.0e-9);
    assert_abs_diff_eq!(values[(0, weights.len() - 1)], 4.5, epsilon = 1.0e-8);
    assert_abs_diff_eq!(derivative[(0, 0)], 0.75, epsilon = 1.0e-6);
    Ok(())
}

#[rstest::rstest]
#[case::between(&[0.0, 0.25, 1.0], &[0.0, 0.25, 0.75])]
#[case::on_grid(&[0.0, 0.75, 1.0], &[0.0, 0.75])]
fn root_truncates_trajectory_and_forward_sensitivities(#[case] samples: &[f64], #[case] expected_times: &[f64]) -> Result<(), Failure> {
    let problem = OdeBuilder::<NalgebraMat<f64>>::new()
        .p([2.0])
        .rtol(1.0e-9)
        .atol([1.0e-10])
        .rhs_sens_implicit(|_, parameters, _, output| output[0] = parameters[0], |_, _, _, _, output| output[0] = 0.0, |_, _, _, direction, output| output[0] = direction[0])
        .init_sens(|_, _, output| output[0] = 3.0, |_, _, _, output| output[0] = 0.0, 1)
        .root_sens_implicit(|_, _, instant, output| output[0] = instant - 0.75, |_, _, _, _, output| output[0] = 0.0, |_, _, _, _, output| output[0] = 0.0, 1)
        .build()?;
    let grid = grid(samples)?;
    let trajectory = ode::trajectory(&problem, Method::Bdf, &grid)?;
    let (forward, sensitivities) = ode::sensitivities(&problem, Method::Bdf, &grid)?;
    for result in [&trajectory, &forward] {
        let times: &[Time] = result.as_ref();
        let values: &DMatrix<f64> = result.as_ref();
        let stop: &Option<Stop> = result.as_ref();
        assert_eq!(*stop, Some(Stop::Root { function: 0 }));
        assert_eq!(times.len(), expected_times.len());
        assert_eq!(values.shape(), (1, expected_times.len()));
        for (index, &instant) in expected_times.iter().enumerate() {
            assert_abs_diff_eq!(times[index].get::<second>(), instant, epsilon = 1.0e-9);
            assert_abs_diff_eq!(values[(0, index)], 2.0_f64.mul_add(instant, 3.0), epsilon = 1.0e-8);
        }
    }
    assert_eq!(sensitivities.len(), 1);
    assert_eq!(sensitivities[0].shape(), (1, expected_times.len()));
    for (column, &instant) in expected_times.iter().enumerate() {
        assert_abs_diff_eq!(sensitivities[0][(0, column)], instant, epsilon = 1.0e-7);
    }
    Ok(())
}

#[test]
fn first_nonfinite_output_reports_its_evaluation_time() -> Result<(), Failure> {
    let problem = OdeBuilder::<NalgebraMat<f64>>::new()
        .rhs_implicit(|_, _, _, output| output[0] = 1.0, |_, _, _, _, output| output[0] = 0.0)
        .init(|_, _, output| output[0] = 0.0, 1)
        .out_implicit(|state, _, instant, output| output[0] = if instant < 0.5 { state[0] } else { f64::NAN }, |_, _, _, direction, output| output[0] = direction[0], 1)
        .build()?;
    let result = ode::trajectory(&problem, Method::Bdf, &grid(&[0.0, 0.25, 0.5, 1.0])?);
    std::assert_matches!(result, Err(rasm_dynamic_simulation::DynamicsError::Diverged { time: Some(time) }) if time == Time::new::<second>(0.5));
    Ok(())
}

#[test]
fn integrated_objective_records_accumulation_and_derivative_at_root() -> Result<(), Failure> {
    let problem = root_adjoint_problem(true)?;
    let (trajectory, gradient) = ode::gradient(&problem, Method::Bdf, &grid(&[0.0, 0.25, 1.0])?, Some(8), |_| vec![])?;
    let values: &DMatrix<f64> = trajectory.as_ref();
    let times: &[Time] = trajectory.as_ref();
    let stop: &Option<Stop> = trajectory.as_ref();
    assert_eq!(*stop, Some(Stop::Root { function: 0 }));
    assert_eq!(values.shape(), (1, 3));
    assert_abs_diff_eq!(times[2].get::<second>(), 0.75, epsilon = 1.0e-9);
    assert_abs_diff_eq!(values[(0, 2)], 2.8125, epsilon = 1.0e-6);
    assert_abs_diff_eq!(gradient[(0, 0)], 0.28125, epsilon = 1.0e-6);
    Ok(())
}
