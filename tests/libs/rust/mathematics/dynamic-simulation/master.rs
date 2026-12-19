use core::iter;
use core::sync::atomic::AtomicBool;
use std::assert_matches;

use approx::assert_abs_diff_eq;
use rasm_dynamic_simulation::lumped::{Instance, Node, Options};
use rasm_dynamic_simulation::ode::Method;
use rasm_dynamic_simulation::{Causality, Connection, DynamicsError, Endpoint, Stop, master};
use uom::si::f64::Time;
use uom::si::time::second;

use crate::{Failure, capacity, grid, precise, rc_network, temperatures, thermal_network};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn rc_subsystem(heat_capacity: f64, conductance: f64, initial: [f64; 2], options: Options) -> Result<master::Subsystem, Failure> {
    Ok(Instance::new(rc_network(heat_capacity, conductance)?, temperatures(initial).to_vec(), Method::Bdf, options)?.into())
}

#[test]
fn initialization_exchanges_boundary_inputs_and_balances_massless_nodes() -> Result<(), Failure> {
    let source = rc_subsystem(2.0, 1.0, [330.0, 310.0], Options::default())?;
    let target_network = thermal_network([Node::Boundary, capacity(0.0), capacity(5.0)], [(0, 1, 2.0), (1, 2, 2.0)])?;
    let target = Instance::new(target_network, temperatures([270.0, 280.0, 300.0]).to_vec(), Method::Bdf, Options::default())?;
    let output = Endpoint { subsystem: 0, reference: 0 };
    let probes = [0, 1, 2].map(|reference| Endpoint { subsystem: 1, reference });
    let grid = grid([0.0, 1.0])?;
    let (trajectory, late) = master::trajectory(vec![source, target.into()], &[Connection { source: output, target: probes[0] }], &grid, &probes, &AtomicBool::new(false))?;
    let values = &trajectory.values;
    assert_eq!(late, []);
    [330.0, 315.0, 300.0].into_iter().enumerate().for_each(|(row, expected)| assert_abs_diff_eq!(values[(row, 0)], expected, epsilon = 1.0e-8));
    Ok(())
}

#[test]
fn coupled_rc_networks_converge_to_monolithic_energy_balance() -> Result<(), Failure> {
    let links = [Connection { source: Endpoint { subsystem: 0, reference: 1 }, target: Endpoint { subsystem: 1, reference: 0 } }, Connection {
        source: Endpoint { subsystem: 1, reference: 1 },
        target: Endpoint { subsystem: 0, reference: 0 },
    }];
    let probes = links.map(|link| link.source);
    let capacities = [3.0, 7.0];
    let initial = [300.0, 330.0];
    let (conductance, duration) = (2.0, 1.5);
    let total = capacities.into_iter().sum::<f64>();
    let equilibrium = iter::zip(capacities, initial).map(|(capacity, temperature)| capacity * temperature).sum::<f64>() / total;
    let decay = f64::exp(-conductance * total * duration / (capacities[0] * capacities[1]));
    let difference = (initial[0] - initial[1]) * decay;
    let exact = [(capacities[1] / total).mul_add(difference, equilibrium), (capacities[0] / total).mul_add(-difference, equilibrium)];
    let solve = |samples| -> Result<f64, Failure> {
        let subsystems = iter::zip(capacities, iter::zip(initial.into_iter().rev(), initial))
            .map(|(capacity, temperatures)| rc_subsystem(capacity, conductance, temperatures.into(), precise()))
            .collect::<Result<Vec<_>, _>>()?;
        let grid = grid((0..=samples).map(|index| duration * f64::from(index) / f64::from(samples)))?;
        let (trajectory, late) = master::trajectory(subsystems, &links, &grid, &probes, &AtomicBool::new(false))?;
        assert_eq!(late.len(), 1, "a two-vertex directed cycle needs precisely one delayed connection");
        assert!(links.contains(&late[0]));
        let values = &trajectory.values;
        assert_eq!(values.shape(), (initial.len(), grid.as_ref().len()));
        iter::zip(values.column(0).iter(), initial).for_each(|(&value, expected)| assert_abs_diff_eq!(value, expected, epsilon = 1.0e-10));
        Ok(iter::zip(values.column(values.ncols() - 1).iter(), exact).map(|(actual, expected)| (actual - expected).abs()).sum::<f64>())
    };
    let coarse = solve(10)?;
    let fine = solve(20)?;
    assert!(fine < 0.7 * coarse, "halving communication step must reduce splitting error: {coarse} -> {fine}");
    assert!(fine < 0.6, "fine-step result deviates from exact exchange by {fine} K");
    Ok(())
}

#[test]
fn cancellation_keeps_initial_outputs_without_advancing() -> Result<(), Failure> {
    let mut subsystem = rc_subsystem(5.0, 2.0, [310.0, 290.0], Options::default())?;
    subsystem.set([(0, 330.0)])?;
    let probes = [0, 1].map(|reference| Endpoint { subsystem: 0, reference });
    let (result, late) = master::trajectory(vec![subsystem], &[], &grid([2.0, 3.0, 4.0])?, &probes, &AtomicBool::new(true))?;
    let stop = &result.stop;
    let times = &result.times;
    let values = &result.values;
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
    let subsystem = rc_subsystem(5.0, 2.0, [330.0, 310.0], Options::default())?;
    let source = Endpoint { subsystem: 0, reference: 0 };
    let target = Endpoint { subsystem: 0, reference: 1 };
    let connection = Connection { source, target };
    let result = master::trajectory(vec![subsystem], &[connection], &grid([0.0, 1.0])?, &[], &AtomicBool::new(false));
    assert_matches!(result, Err(errors) if matches!(errors.first(), DynamicsError::Connection { connection: actual, .. } if *actual == connection));
    Ok(())
}

#[test]
fn invalid_coupling_endpoints_are_reported_with_expected_causality() -> Result<(), Failure> {
    let source = Endpoint { subsystem: 0, reference: 2 };
    let target = Endpoint { subsystem: 1, reference: 0 };
    let subsystem = rc_subsystem(5.0, 2.0, [330.0, 310.0], Options::default())?;
    let result = master::trajectory(vec![subsystem], &[Connection { source, target }], &grid([0.0, 1.0])?, &[], &AtomicBool::new(false));
    assert_matches!(result, Err(errors) if errors.len().get() == 2 &&
        errors.iter().any(|error| matches!(error, DynamicsError::Endpoint { endpoint, causality: Causality::Output } if *endpoint == source)) &&
        errors.iter().any(|error| matches!(error, DynamicsError::Endpoint { endpoint, causality: Causality::Input } if *endpoint == target)));
    Ok(())
}

#[test]
fn invalid_reference_batch_does_not_apply_valid_inputs() -> Result<(), Failure> {
    let mut subsystem = rc_subsystem(5.0, 2.0, [330.0, 310.0], Options::default())?;
    let refused = subsystem.set([(0, 350.0), (2, 99.0), (99, 0.0)]);
    assert_matches!(refused, Err(errors) if matches!(errors.as_ref(), [DynamicsError::Reference { reference: 2 }, DynamicsError::Reference { reference: 99 }]));
    let (result, _) = master::trajectory(vec![subsystem], &[], &grid([0.0, 1.0])?, &[Endpoint { subsystem: 0, reference: 0 }], &AtomicBool::new(true))?;
    let values = &result.values;
    assert_abs_diff_eq!(values[(0, 0)], 330.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn stepping_failure_identifies_subsystem_and_communication_instant() -> Result<(), Failure> {
    let network = thermal_network([Node::Boundary, capacity(0.0), capacity(5.0)], [(0, 1, 2.0), (1, 2, 2.0)])?;
    let subsystem = Instance::new(network, temperatures([330.0, 315.0, 300.0]).to_vec(), Method::Tsit45, Options::default())?;
    let grid = grid([2.0, 3.0])?;
    let errors = master::trajectory(vec![subsystem.into()], &[], &grid, &[], &AtomicBool::new(false)).err().ok_or(core::panic::Location::caller())?;
    assert_matches!(errors.first(), DynamicsError::Subsystem { subsystem: 0, time, source } if *time == Time::new::<second>(2.0) &&
        matches!(source.as_ref(), DynamicsError::Solver(diffsol::DiffsolError::OdeSolverError(diffsol::error::OdeSolverError::MassMatrixNotSupported))));
    Ok(())
}
