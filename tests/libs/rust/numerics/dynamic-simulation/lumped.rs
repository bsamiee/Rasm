use core::iter;
use std::assert_matches;

use approx::{assert_abs_diff_eq, assert_relative_eq};
use diffsol::{FaerVec, Vector as _};
use nalgebra::DMatrix;
use nonempty_collections::nev;
use petgraph::graph::{EdgeIndex, NodeIndex};
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_dynamic_simulation::ode::{self, Method};
use rasm_dynamic_simulation::{DynamicsError, Node, Options, Parameter, Quantity, Setting, parameters, problem, steady};
use rstest::rstest;
use uom::si::f64::{Power, TemperatureInterval, ThermodynamicTemperature, Time};
use uom::si::power::watt;
use uom::si::temperature_interval;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;

use crate::{Failure, Missing, capacity, grid, precise, temperatures, thermal_network};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::bdf(Method::Bdf)]
#[case::tr_bdf2(Method::TrBdf2)]
#[case::esdirk(Method::Esdirk34)]
#[case::tsit(Method::Tsit45)]
fn rc_step_response_and_parameter_derivatives(#[case] method: Method) -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let initial = temperatures(&[330.0, 290.0]);
    let times = [0.0, 0.25, 1.0, 3.0];
    let grid = grid(&times)?;
    let sensors = Options { sensors: Some(nev![NodeIndex::new(1), NodeIndex::new(0)]), ..precise() };
    let problem = problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, gains| gains[1] = Power::new::<watt>(4.0), sensors)?;
    let (trajectory, sensitivities) = ode::sensitivities(&problem, method, &grid)?;
    let output = ode::trajectory(&problem, method, &grid)?;
    let stop = &trajectory.stop;
    let values = &trajectory.values;
    let temperatures = &output.values;
    assert_eq!(*stop, None);
    assert_eq!(values.shape(), (2, 4));
    assert_eq!(sensitivities.len(), 2);
    times.iter().enumerate().for_each(|(column, &instant)| {
        let decay = f64::exp(-0.4 * instant);
        let expected = 42.0_f64.mul_add(-decay, 332.0);
        let d_g = (42.0 * instant / 5.0).mul_add(decay, -(1.0 - decay));
        let d_c = -42.0 * 2.0 * instant / 25.0 * decay;
        assert_abs_diff_eq!(values[(0, column)], expected, epsilon = 3.0e-5);
        assert_abs_diff_eq!(temperatures[(0, column)], expected, epsilon = 3.0e-5);
        assert_abs_diff_eq!(values[(1, column)], 330.0, epsilon = 1.0e-10);
        assert_abs_diff_eq!(sensitivities[0][(0, column)], d_g, epsilon = 1.0e-4);
        assert_abs_diff_eq!(sensitivities[1][(0, column)], d_c, epsilon = 1.0e-4);
        assert_abs_diff_eq!(sensitivities[0][(1, column)], 0.0, epsilon = 1.0e-10);
        assert_abs_diff_eq!(sensitivities[1][(1, column)], 0.0, epsilon = 1.0e-10);
    });
    Ok(())
}

#[rstest]
#[case::bdf(Method::Bdf)]
#[case::tr_bdf2(Method::TrBdf2)]
#[case::esdirk(Method::Esdirk34)]
#[case::tsit(Method::Tsit45)]
fn adjoint_discrete_temperature_objectives(#[case] method: Method) -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let initial = temperatures(&[330.0, 290.0]);
    let times = [0.0, 1.0, 3.0];
    let problem = problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), precise())?;
    let (_, gradient) = ode::gradient(&problem, method, &grid(&times)?, Some(10), |_| {
        vec![DMatrix::from_row_slice(2, 3, &[0.0, 3.0, -1.0, 0.0, 1.0, 2.0]), DMatrix::from_row_slice(2, 3, &[0.0, 0.0, 0.0, 0.0, 1.0, -1.0])]
    })?;
    let first = 40.0 * f64::exp(-0.4) / 5.0;
    let at_three = 120.0 * f64::exp(-1.2) / 5.0;
    assert_eq!(gradient.shape(), (2, 2));
    assert_abs_diff_eq!(gradient[(0, 0)], 2.0_f64.mul_add(at_three, first), epsilon = 3.0e-3);
    assert_abs_diff_eq!(gradient[(1, 0)], -0.4 * (2.0_f64.mul_add(at_three, first)), epsilon = 3.0e-3);
    assert_abs_diff_eq!(gradient[(0, 1)], first - at_three, epsilon = 3.0e-3);
    assert_abs_diff_eq!(gradient[(1, 1)], -0.4 * (first - at_three), epsilon = 3.0e-3);
    Ok(())
}

#[rstest]
#[case::bdf(Method::Bdf)]
#[case::tr_bdf2(Method::TrBdf2)]
#[case::esdirk(Method::Esdirk34)]
fn series_dae_preserves_flux_balance(#[case] method: Method) -> Result<(), Failure> {
    let network = thermal_network(&[capacity(6.0), capacity(0.0), Node::Boundary], &[(0, 1, 2.0), (1, 2, 6.0)])?;
    let initial = temperatures(&[280.0, 295.0, 320.0]);
    let instants = [0.0, 0.25, 1.0, 2.0];
    let problem = problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), precise())?;
    let result = ode::trajectory(&problem, method, &grid(&instants)?)?;
    let values = &result.values;
    assert_eq!(values.shape(), (3, 4));
    instants.iter().enumerate().for_each(|(column, &instant)| {
        let expected = 40.0_f64.mul_add(-f64::exp(-0.25 * instant), 320.0);
        let (mass, junction, boundary) = (values[(0, column)], values[(1, column)], values[(2, column)]);
        assert_abs_diff_eq!(mass, expected, epsilon = 5.0e-5);
        assert_abs_diff_eq!(junction, 0.25_f64.mul_add(expected, 240.0), epsilon = 5.0e-5);
        assert_abs_diff_eq!(boundary, 320.0, epsilon = 1.0e-9);
        assert_abs_diff_eq!(6.0_f64.mul_add(boundary - junction, 2.0 * (mass - junction)), 0.0, epsilon = 1.0e-5);
    });
    Ok(())
}

#[rstest]
#[case::bdf(Method::Bdf)]
#[case::tr_bdf2(Method::TrBdf2)]
#[case::esdirk(Method::Esdirk34)]
fn stiff_separated_time_scales(#[case] method: Method) -> Result<(), Failure> {
    let network = thermal_network(&[capacity(0.0001), Node::Boundary, capacity(100.0)], &[(0, 1, 1.0), (2, 1, 1.0)])?;
    let initial = temperatures(&[280.0, 330.0, 290.0]);
    let times = [0.0, 0.0001, 0.01, 10.0, 100.0];
    let problem = problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), precise())?;
    let result = ode::trajectory(&problem, method, &grid(&times)?)?;
    let values = &result.values;
    assert_eq!(values.shape(), (3, 5));
    times.iter().enumerate().for_each(|(column, &instant)| {
        assert_abs_diff_eq!(values[(0, column)], 50.0_f64.mul_add(-f64::exp(-instant / 0.0001), 330.0), epsilon = 1.0e-4);
        assert_abs_diff_eq!(values[(2, column)], 40.0_f64.mul_add(-f64::exp(-instant / 100.0), 330.0), epsilon = 1.0e-4);
    });
    Ok(())
}

#[test]
fn sweep_preserves_design_order_and_rebuilds_capacity_scaling() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let initial = temperatures(&[330.0, 290.0]);
    let grid = grid(&[0.0, 1.0])?;
    let design = DMatrix::from_column_slice(2, 4, &[2.0, 5.0, 3.0, 6.0, 9.0, 3.0, 7.0, 10.0]);
    let outputs = ode::sweep(|| problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), precise()), |scenario| ode::trajectory(scenario, Method::Bdf, &grid), design.as_view());
    assert_eq!(outputs.len(), 4);
    outputs.into_iter().zip([0.4, 0.5, 3.0, 0.7]).try_for_each(|(output, rate)| {
        let result = output?;
        let values = &result.values;
        assert_abs_diff_eq!(values[(1, 1)], 40.0_f64.mul_add(-f64::exp(-rate), 330.0), epsilon = 1.0e-4);
        Ok::<(), Failure>(())
    })
}

#[test]
fn steady_series_conduction_with_nonzero_heat() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(2.0), capacity(0.0), Node::Boundary], &[(0, 1, 2.0), (1, 2, 4.0), (2, 3, 2.0)])?;
    let result = steady(&network, Time::new::<second>(3.0), |_, values| values.copy_from_slice(&temperatures(&[300.0, 0.0, 0.0, 340.0])), |_, gains| gains[1] = Power::new::<watt>(20.0))?;
    assert_eq!(result.len(), 4);
    iter::zip(&result, [300.0, 322.0, 328.0, 340.0]).for_each(|(value, expected)| assert_abs_diff_eq!(value.get::<kelvin>(), expected, epsilon = 1.0e-10));
    Ok(())
}

#[property_test(config = proptest::test_runner::Config { cases: 32, ..proptest::test_runner::Config::default() })]
fn connected_thermal_graph_obeys_kirchhoff_and_maximum_principle(
    #[strategy = proptest::collection::vec((0.5_f64..5., 0.5_f64..5.), 2..7)] branches: Vec<(f64, f64)>,
    #[strategy = 270.0_f64..300.] low: f64,
    #[strategy = 310.0_f64..350.] high: f64,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let interior_count = branches.len();
    let nodes = iter::once(Node::Boundary).chain(iter::repeat_n(capacity(5.0), interior_count)).chain(iter::once(Node::Boundary)).collect::<Vec<_>>();
    let edges = branches.iter().enumerate().flat_map(|(index, &(chain, cross))| [(index + 1, index + 2, chain), (0, index + 1, cross)]).collect::<Vec<_>>();
    let network = thermal_network(&nodes, &edges).map_err(Failure::from)?;
    let result = steady(
        &network,
        Time::new::<second>(0.0),
        |_, values| {
            values[0] = ThermodynamicTemperature::new::<kelvin>(low);
            values[interior_count + 1] = ThermodynamicTemperature::new::<kelvin>(high);
        },
        |_, _| (),
    )
    .map_err(Failure::from)?;
    let values = result.iter().map(ThermodynamicTemperature::get::<kelvin>).collect::<Vec<_>>();
    prop_assert_eq!(values.len(), interior_count + 2);
    prop_assert!((values[0] - low).abs() < 1.0e-10 && (values[interior_count + 1] - high).abs() < 1.0e-10);
    (1..=interior_count).try_for_each(|node| {
        let residual = edges
            .iter()
            .filter_map(|&(from, to, conductance)| match (from == node, to == node) {
                (true, false) => Some(conductance * (values[to] - values[node])),
                (false, true) => Some(conductance * (values[from] - values[node])),
                _ => None,
            })
            .sum::<f64>();
        prop_assert!(residual.abs() < 1.0e-10, "node {} Kirchhoff residual {}", node, residual);
        prop_assert!(values[node] >= low - 1.0e-10 && values[node] <= high + 1.0e-10);
        Ok(())
    })
}

#[test]
fn parameters_follow_edge_order_and_exclude_massless_and_boundary_nodes() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(0.0), capacity(11.0), capacity(5.0)], &[(1, 2, 7.0), (0, 1, 3.0), (2, 3, 2.0)])?;
    assert_eq!(
        parameters(&network).collect::<Vec<_>>(),
        vec![
            (Parameter::Conductance(EdgeIndex::new(0)), 7.0),
            (Parameter::Conductance(EdgeIndex::new(1)), 3.0),
            (Parameter::Conductance(EdgeIndex::new(2)), 2.0),
            (Parameter::Capacity(NodeIndex::new(2)), 11.0),
            (Parameter::Capacity(NodeIndex::new(3)), 5.0)
        ]
    );
    Ok(())
}

#[rstest]
#[case::negative(-1.0)]
#[case::infinite(f64::INFINITY)]
#[case::nan(f64::NAN)]
fn invalid_capacity_is_reported_with_node(#[case] value: f64) {
    let refused = thermal_network(&[Node::Boundary, capacity(value)], &[(0, 1, 2.0)]);
    assert_matches!(refused, Err(errors) if matches!(errors.first(), DynamicsError::Capacity { node, .. } if node.index() == 1) && errors.len().get() == 1);
}

#[rstest]
#[case::zero(0.0)]
#[case::negative(-2.0)]
#[case::infinite(f64::INFINITY)]
#[case::nan(f64::NAN)]
#[case::subnormal(f64::MIN_POSITIVE / 2.0)]
fn invalid_conductance_is_reported_with_edge(#[case] value: f64) {
    assert_matches!(thermal_network(&[Node::Boundary, capacity(1.0)], &[(0, 1, value)]), Err(errors) if matches!(errors.first(), DynamicsError::Conductance { edge, .. } if edge.index() == 0) && errors.len().get() == 1);
}

#[test]
fn wrong_initial_size_reports_expected_and_found() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(1.0)], &[(0, 1, 1.0)])?;
    let initial = temperatures(&[300.0]);
    assert_matches!(problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), precise()).map(drop), Err(DynamicsError::Initial { nodes: 2, found: 1 }));
    Ok(())
}

#[test]
fn invalid_settings_are_accumulated() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(1.0)], &[(0, 1, 1.0)])?;
    let initial = temperatures(&[300.0, f64::NAN]);
    let options = Options {
        rtol: Some(-1.0),
        atol: Some(TemperatureInterval::new::<temperature_interval::kelvin>(0.0)),
        sens_rtol: Some(f64::INFINITY),
        sens_atol: Some(TemperatureInterval::new::<temperature_interval::kelvin>(-1.0)),
        sensors: Some(nev![NodeIndex::new(2)]),
    };
    let refused = problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), options);
    let settings = match refused.err().ok_or(Failure::Missing(Missing::InvalidSettingsError))? {
        DynamicsError::Settings { settings } => Ok(settings),
        unexpected => Err(unexpected),
    }?;
    assert_eq!(settings.len().get(), 6);
    assert!(settings.iter().any(|setting| matches!(setting, Setting::InitialTemperature { node } if node.index() == 1)));
    assert!(settings.iter().any(|setting| matches!(setting, Setting::RelativeTolerance { quantity: Quantity::State, .. })));
    assert!(settings.iter().any(|setting| matches!(setting, Setting::AbsoluteTolerance { quantity: Quantity::State, .. })));
    assert!(settings.iter().any(|setting| matches!(setting, Setting::RelativeTolerance { quantity: Quantity::Sensitivity, .. })));
    assert!(settings.iter().any(|setting| matches!(setting, Setting::AbsoluteTolerance { quantity: Quantity::Sensitivity, .. })));
    assert!(settings.iter().any(|setting| matches!(setting, Setting::Sensor { sensor, nodes: 2 } if sensor.index() == 2)));
    Ok(())
}

#[test]
fn steady_requires_boundary_in_each_component() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(1.0), capacity(2.0), capacity(3.0)], &[(0, 1, 1.0), (2, 3, 2.0)])?;
    let result = steady(&network, Time::new::<second>(0.0), |_, _| (), |_, _| ());
    let components = match result.err().ok_or(Failure::Missing(Missing::FloatingComponentError))? {
        DynamicsError::Floating { components } => Ok(components),
        unexpected => Err(unexpected),
    }?;
    assert_eq!(components.len().get(), 1);
    assert_eq!(components.first().iter().map(|node| node.index()).collect::<std::collections::BTreeSet<_>>(), [2, 3].into_iter().collect());
    Ok(())
}

#[test]
fn boundary_only_network_has_no_transient_state() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, Node::Boundary], &[(0, 1, 3.0)])?;
    let initial = temperatures(&[300.0, 330.0]);
    assert_matches!(problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), precise()).map(drop), Err(DynamicsError::State { nodes: 2 }));
    Ok(())
}

#[test]
fn nonfinite_forcing_reports_both_boundary_and_power_inputs() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let instant = Time::new::<second>(3.0);
    let result = steady(&network, instant, |_, values| values[0] = ThermodynamicTemperature::new::<kelvin>(f64::INFINITY), |_, gains| gains[1] = Power::new::<watt>(f64::NAN));
    assert_matches!(result, Err(DynamicsError::Forcing { time, values }) if time == instant && values.iter().map(|(node, _)| node.index()).eq([0, 1]));
    Ok(())
}

#[test]
fn sweep_refuses_dimension_mismatch_before_solver() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let initial = temperatures(&[330.0, 290.0]);
    let design = DMatrix::from_column_slice(1, 2, &[2.0, 3.0]);
    let grid = grid(&[0.0, 1.0])?;
    let outputs = ode::sweep(|| problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), precise()), |scenario| ode::trajectory(scenario, Method::Bdf, &grid), design.as_view());
    assert_matches!(&outputs, [Err(DynamicsError::Parameters { expected: 2, found: 1 }), Err(DynamicsError::Parameters { expected: 2, found: 1 })]);
    Ok(())
}

#[test]
fn sweep_reports_invalid_design_lanes_without_discarding_other_scenarios() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let initial = temperatures(&[330.0, 290.0]);
    let design = DMatrix::from_column_slice(2, 3, &[f64::NAN, 5.0, 3.0, 6.0, f64::INFINITY, f64::NAN]);
    let grid = grid(&[0.0, 1.0])?;
    let outputs = ode::sweep(|| problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), precise()), |scenario| ode::trajectory(scenario, Method::Bdf, &grid), design.as_view());
    let (first, result, last) = match &outputs {
        [Err(DynamicsError::Design { column: 0, rows: first }), Ok(result), Err(DynamicsError::Design { column: 2, rows: last })] => Ok((first, result, last)),
        _ => Err(Failure::Missing(Missing::ValidScenarioBetweenRejectedDesignColumns)),
    }?;
    assert!(first.iter().copied().eq([0]) && last.iter().copied().eq([0, 1]));
    let values = &result.values;
    assert_abs_diff_eq!(values[(1, 1)], 40.0_f64.mul_add(-f64::exp(-0.5), 330.0), epsilon = 1.0e-4);
    Ok(())
}

#[test]
fn adjoint_requires_a_discrete_objective_when_output_is_not_integrated() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let initial = temperatures(&[330.0, 290.0]);
    let problem = problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), precise())?;
    let result = ode::gradient(&problem, Method::Bdf, &grid(&[0.0, 1.0])?, None, |_| vec![]);
    assert_matches!(result, Err(DynamicsError::Cotangents { found: 0, integrated: None }));
    Ok(())
}

#[test]
fn adjoint_validates_every_cotangent_lane() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, capacity(5.0)], &[(0, 1, 2.0)])?;
    let initial = temperatures(&[330.0, 290.0]);
    let problem = problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), precise())?;
    let result = ode::gradient(&problem, Method::Bdf, &grid(&[0.0, 1.0])?, None, |_| vec![DMatrix::zeros(2, 1), DMatrix::zeros(2, 2), DMatrix::from_element(2, 2, f64::NAN)]);
    assert_matches!(result, Err(DynamicsError::CotangentValues { lanes, shape: (2, 2) }) if lanes.iter().copied().eq([0, 2]));
    Ok(())
}

#[test]
fn steady_boundary_only_network_returns_prescribed_temperatures() -> Result<(), Failure> {
    let network = thermal_network(&[Node::Boundary, Node::Boundary], &[(0, 1, 3.0)])?;
    let prescribed = temperatures(&[300.0, 340.0]);
    let result = steady(&network, Time::new::<second>(0.0), |_, values| values.copy_from_slice(&prescribed), |_, _| ())?;
    assert_eq!(result, prescribed);
    Ok(())
}

#[test]
fn adjoint_quadratic_cost_derivative_agrees_with_perturbed_trajectories() -> Result<(), Failure> {
    let initial = temperatures(&[350.0, 290.0]);
    let network = thermal_network(&[Node::Boundary, capacity(4.0)], &[(0, 1, 3.0)])?;
    let grid = grid(&[0.0, 1.0, 2.0])?;
    let make_problem = || problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), precise());
    let (forward, sensitivity) = ode::sensitivities(&make_problem()?, Method::Bdf, &grid)?;
    let mut adjoint = make_problem()?;
    adjoint.param_rtol = Some(1.0e-12);
    adjoint.adjoint_rtol = Some(1.0e-12);
    adjoint.param_atol = Some(FaerVec::from_vec(vec![1.0e-12; 2], *adjoint.context()));
    let (trajectory, gradient) = ode::gradient(&adjoint, Method::Bdf, &grid, None, |trajectory| {
        let values = &trajectory.values;
        vec![DMatrix::from_row_slice(2, 3, &[0.0, 0.0, 0.0, 0.0, 2.0 * (values[(1, 1)] - 315.0), 4.0 * (values[(1, 2)] - 330.0)])]
    })?;
    let outputs = &forward.values;
    let adjoint_values = &trajectory.values;
    assert_abs_diff_eq!(outputs[(1, 2)], adjoint_values[(1, 2)], epsilon = 1.0e-6);
    let cost = |values: &DMatrix<f64>| 2.0_f64.mul_add((values[(1, 2)] - 330.0).powi(2), (values[(1, 1)] - 315.0).powi(2));
    let perturbation = 0.001;
    let design = DMatrix::from_column_slice(2, 4, &[3.0 + perturbation, 4.0, 3.0 - perturbation, 4.0, 3.0, 4.0 + perturbation, 3.0, 4.0 - perturbation]);
    let costs = ode::sweep(make_problem, |scenario| ode::trajectory(scenario, Method::Bdf, &grid).map(|result| cost(&result.values)), design.as_view()).into_iter().try_collect::<Vec<_>>()?;
    (0..2).for_each(|parameter| {
        let derivative = (2.0 * (outputs[(1, 1)] - 315.0)).mul_add(sensitivity[parameter][(1, 1)], 4.0 * (outputs[(1, 2)] - 330.0) * sensitivity[parameter][(1, 2)]);
        let finite_difference = (costs[2 * parameter] - costs[2 * parameter + 1]) / (2.0 * perturbation);
        assert_relative_eq!(gradient[(parameter, 0)], derivative, max_relative = 1.0e-6);
        assert_abs_diff_eq!(gradient[(parameter, 0)], finite_difference, epsilon = 3.0e-3);
    });
    Ok(())
}
