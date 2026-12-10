use core::sync::atomic::AtomicBool;
use std::assert_matches;

use approx::assert_abs_diff_eq;
use rasm_dynamic_simulation::ode::Method;
use rasm_dynamic_simulation::{Causality, Connection, DynamicsError, Endpoint, Node, Options, Stop, instance, master};
use uom::si::f64::Time;
use uom::si::time::second;

use crate::{Failure, capacity, grid, precise, temperatures, thermal_network};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn initialization_exchanges_boundary_inputs_and_balances_massless_nodes() -> Result<(), Failure> {
    let source_network = thermal_network(&[Node::Boundary, capacity(2.0)], &[(0, 1, 1.0)])?;
    let target_network = thermal_network(&[Node::Boundary, capacity(0.0), capacity(5.0)], &[(0, 1, 2.0), (1, 2, 2.0)])?;
    let source = instance(source_network, temperatures(&[330.0, 310.0]), Method::Bdf, Options::default())?;
    let target = instance(target_network, temperatures(&[270.0, 280.0, 300.0]), Method::Bdf, Options::default())?;
    let output = Endpoint { subsystem: 0, reference: 0 };
    let probes = [0, 1, 2].map(|reference| Endpoint { subsystem: 1, reference });
    let grid = grid(&[0.0, 1.0])?;
    let (trajectory, late) = master::trajectory(vec![source.into(), target.into()], &[Connection { source: output, target: probes[0] }], &grid, &probes, &AtomicBool::new(false))?;
    let values: &nalgebra::DMatrix<f64> = trajectory.as_ref();
    assert_eq!(late, []);
    assert_abs_diff_eq!(values[(0, 0)], 330.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(values[(1, 0)], 315.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(values[(2, 0)], 300.0, epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn coupled_rc_networks_converge_to_monolithic_energy_balance() -> Result<(), Failure> {
    let links = [
        Connection { source: Endpoint { subsystem: 0, reference: 1 }, target: Endpoint { subsystem: 1, reference: 0 } },
        Connection { source: Endpoint { subsystem: 1, reference: 1 }, target: Endpoint { subsystem: 0, reference: 0 } },
    ];
    let probes = links.map(|link| link.source);
    let solve = |samples| -> Result<[f64; 2], Failure> {
        let subsystems = [(3.0, [330.0, 300.0]), (7.0, [300.0, 330.0])]
            .into_iter()
            .map(|(heat_capacity, values)| {
                let network = thermal_network(&[Node::Boundary, capacity(heat_capacity)], &[(0, 1, 2.0)])?;
                Ok::<_, Failure>(instance(network, temperatures(&values), Method::Bdf, precise())?.into())
            })
            .collect::<Result<Vec<_>, _>>()?;
        let instants = (0..=samples).map(|index| 1.5 * f64::from(index) / f64::from(samples)).collect::<Vec<_>>();
        let (trajectory, late) = master::trajectory(subsystems, &links, &grid(&instants)?, &probes, &AtomicBool::new(false))?;
        assert_eq!(late.len(), 1, "a two-vertex directed cycle needs precisely one delayed connection");
        assert!(links.contains(&late[0]));
        let values: &nalgebra::DMatrix<f64> = trajectory.as_ref();
        assert_eq!(values.shape(), (2, instants.len()));
        assert_abs_diff_eq!(values[(0, 0)], 300.0, epsilon = 1.0e-10);
        assert_abs_diff_eq!(values[(1, 0)], 330.0, epsilon = 1.0e-10);
        Ok([values[(0, instants.len() - 1)], values[(1, instants.len() - 1)]])
    };
    let delta = -30.0 * f64::exp(-2.0 * (1.0 / 3.0 + 1.0 / 7.0) * 1.5);
    let exact = [0.7_f64.mul_add(delta, 321.0), 0.3_f64.mul_add(-delta, 321.0)];
    let coarse = solve(10)?;
    let fine = solve(20)?;
    let error = |values: [f64; 2]| values.into_iter().zip(exact).map(|(actual, expected)| (actual - expected).abs()).sum::<f64>();
    assert!(error(fine) < 0.7 * error(coarse), "halving communication step must reduce splitting error: {} -> {}", error(coarse), error(fine));
    assert!(error(fine) < 0.6, "fine-step result deviates from exact exchange by {} K", error(fine));
    Ok(())
}

#[test]
fn cancellation_keeps_initial_outputs_without_advancing() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let mut subsystem: master::Subsystem = instance(network, temperatures(&[310.0, 290.0]), Method::Bdf, Options::default())?.into();
    subsystem.set([(0, 330.0)])?;
    let probes = [0, 1].map(|reference| Endpoint { subsystem: 0, reference });
    let (result, late) = master::trajectory(vec![subsystem], &[], &grid(&[2.0, 3.0, 4.0])?, &probes, &AtomicBool::new(true))?;
    let stop: &Option<Stop> = result.as_ref();
    let times: &[Time] = result.as_ref();
    let values: &nalgebra::DMatrix<f64> = result.as_ref();
    assert_eq!(*stop, Some(Stop::Cancelled));
    assert_eq!(times, &[Time::new::<second>(2.0)]);
    assert_eq!(late, []);
    assert_eq!(values.shape(), (2, 1));
    assert_abs_diff_eq!(values[(0, 0)], 330.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!(values[(1, 0)], 290.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn incompatible_temperature_to_heat_connection_is_refused() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let subsystem = instance(network, temperatures(&[330.0, 310.0]), Method::Bdf, Options::default())?;
    let source = Endpoint { subsystem: 0, reference: 0 };
    let target = Endpoint { subsystem: 0, reference: 1 };
    let connection = Connection { source, target };
    let result = master::trajectory(vec![subsystem.into()], &[connection], &grid(&[0.0, 1.0])?, &[], &AtomicBool::new(false));
    assert_matches!(result, Err(errors) if matches!(errors.first(), DynamicsError::Connection { connection: actual, .. } if *actual == connection));
    Ok(())
}

#[test]
fn invalid_coupling_endpoints_are_reported_with_expected_causality() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let source = Endpoint { subsystem: 0, reference: 2 };
    let target = Endpoint { subsystem: 1, reference: 0 };
    let subsystem = instance(network, temperatures(&[330.0, 310.0]), Method::Bdf, Options::default())?;
    let result = master::trajectory(vec![subsystem.into()], &[Connection { source, target }], &grid(&[0.0, 1.0])?, &[], &AtomicBool::new(false));
    assert_matches!(result, Err(errors) if errors.len().get() == 2 &&
        errors.iter().any(|error| matches!(error, DynamicsError::Endpoint { endpoint, causality: Causality::Output } if *endpoint == source)) &&
        errors.iter().any(|error| matches!(error, DynamicsError::Endpoint { endpoint, causality: Causality::Input } if *endpoint == target)));
    Ok(())
}

#[test]
fn invalid_reference_batch_does_not_apply_valid_inputs() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let mut subsystem: master::Subsystem = instance(network, temperatures(&[330.0, 310.0]), Method::Bdf, Options::default())?.into();
    let refused = subsystem.set([(0, 350.0), (2, 99.0), (99, 0.0)]);
    assert_matches!(refused, Err(errors) if errors.iter().filter_map(|error| match error {
        DynamicsError::Reference { reference } => Some(*reference),
        _ => None,
    }).eq([2, 99]) && errors.len().get() == 2);
    let (result, _) = master::trajectory(vec![subsystem], &[], &grid(&[0.0, 1.0])?, &[Endpoint { subsystem: 0, reference: 0 }], &AtomicBool::new(true))?;
    let values: &nalgebra::DMatrix<f64> = result.as_ref();
    assert_abs_diff_eq!(values[(0, 0)], 330.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn stepping_failure_identifies_subsystem_and_communication_instant() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(0.0), capacity(5.0)], &[(0, 1, 2.0), (1, 2, 2.0)])?;
    let subsystem = instance(network, temperatures(&[330.0, 315.0, 300.0]), Method::Tsit45, Options::default())?;
    let grid = grid(&[2.0, 3.0])?;
    let result = master::trajectory(vec![subsystem.into()], &[], &grid, &[], &AtomicBool::new(false));
    let Err(errors) = result else {
        return Err(Failure::Missing("explicit method refusal through master"));
    };
    assert_matches!(errors.first(), DynamicsError::Subsystem { subsystem: 0, time, source } if *time == Time::new::<second>(2.0) &&
        matches!(&**source, DynamicsError::Solver(diffsol::DiffsolError::OdeSolverError(diffsol::error::OdeSolverError::MassMatrixNotSupported))));
    Ok(())
}
