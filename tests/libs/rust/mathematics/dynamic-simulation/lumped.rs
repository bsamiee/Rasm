use core::panic::Location;
use core::{assert_matches, iter};
use std::borrow::Cow;
use std::collections::BTreeSet;

use approx::{assert_abs_diff_eq, assert_relative_eq};
use diffsol::{FaerVec, Vector as _};
use nalgebra::{DMatrix, DMatrixView};
use nonempty_collections::{NEVec, nev};
use petgraph::data::{Element, FromElements as _};
use petgraph::graph::{EdgeIndex, NodeIndex, UnGraph};
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_dynamic_simulation::lumped::{Network, Node, Options, Parameter, Quantity, Setting};
use rasm_dynamic_simulation::ode::{self, Method};
use rasm_dynamic_simulation::{DynamicsError, Trajectory};
use rstest::rstest;
use uom::si::f64::{HeatCapacity, Power, TemperatureInterval, ThermalConductance, ThermodynamicTemperature, Time};
use uom::si::heat_capacity::joule_per_kelvin;
use uom::si::power::watt;
use uom::si::temperature_interval;
use uom::si::thermal_conductance::watt_per_kelvin;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;

use crate::errors::Failure;
use crate::ode::grid;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn rc_sweep(design: DMatrixView<'_, f64>) -> Result<Vec<Result<Trajectory, DynamicsError>>, Failure> {
    let network = rc_network(5.0, 2.0)?;
    let initial = temperatures([330.0, 290.0]);
    let grid = grid([0.0, 1.0])?;
    Ok(ode::sweep(
        || Network::problem(Cow::Borrowed(&network), Cow::Borrowed(&initial), Time::new::<second>(0.0), |_, _| (), |_, _| (), precise()),
        |scenario| ode::trajectory(scenario, Method::Bdf, &grid),
        design,
    ))
}

// --- [FIXTURES] ------------------------------------------------------------------------

pub(super) fn thermal_network(nodes: impl IntoIterator<Item = Node>, edges: impl IntoIterator<Item = (usize, usize, f64)>) -> Result<Network, NEVec<DynamicsError>> {
    let nodes = nodes.into_iter().map(|weight| Element::Node { weight });
    let edges = edges.into_iter().map(|(source, target, conductance)| Element::Edge { source, target, weight: ThermalConductance::new::<watt_per_kelvin>(conductance) });
    Network::new(UnGraph::from_elements(nodes.chain(edges)))
}

pub(super) fn rc_network(heat_capacity: f64, conductance: f64) -> Result<Network, NEVec<DynamicsError>> { thermal_network([Node::Boundary, capacity(heat_capacity)], [(0, 1, conductance)]) }

pub(super) fn capacity(value: f64) -> Node { Node::Capacity(HeatCapacity::new::<joule_per_kelvin>(value)) }

pub(super) fn temperatures<const N: usize>(values: [f64; N]) -> [ThermodynamicTemperature; N] { values.map(ThermodynamicTemperature::new::<kelvin>) }

pub(super) fn precise() -> Options {
    let tolerance = 1.0e-10;
    let absolute = TemperatureInterval::new::<temperature_interval::kelvin>(tolerance);
    Options { rtol: Some(tolerance), atol: Some(absolute), sens_rtol: Some(tolerance), sens_atol: Some(absolute), ..Options::default() }
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [NETWORK_CONSTRUCTION]

#[rstest]
#[case::negative(-1.0)]
#[case::infinite(f64::INFINITY)]
#[case::nan(f64::NAN)]
fn invalid_capacity_is_reported_with_node(#[case] value: f64) {
    let refused = rc_network(value, 2.0);
    assert_matches!(refused, Err(errors) if matches!(errors.first(), DynamicsError::Capacity { node, .. } if node.index() == 1) && errors.len().get() == 1);
}

#[rstest]
#[case::zero(0.0)]
#[case::negative(-2.0)]
#[case::infinite(f64::INFINITY)]
#[case::nan(f64::NAN)]
#[case::subnormal(f64::MIN_POSITIVE / 2.0)]
fn invalid_conductance_is_reported_with_edge(#[case] value: f64) {
    assert_matches!(
        rc_network(1.0, value),
        Err(errors) if matches!(errors.first(), DynamicsError::Conductance { edge, .. } if edge.index() == 0) && errors.len().get() == 1
    );
}

#[test]
fn parameters_follow_edge_order_and_exclude_massless_and_boundary_nodes() -> Result<(), Failure> {
    let network = thermal_network([Node::Boundary, capacity(0.0), capacity(11.0), capacity(5.0)], [(1, 2, 7.0), (0, 1, 3.0), (2, 3, 2.0)])?;
    assert_eq!(network.parameters().collect::<Vec<_>>(), [
        (Parameter::Conductance(EdgeIndex::new(0)), 7.0),
        (Parameter::Conductance(EdgeIndex::new(1)), 3.0),
        (Parameter::Conductance(EdgeIndex::new(2)), 2.0),
        (Parameter::Capacity(NodeIndex::new(2)), 11.0),
        (Parameter::Capacity(NodeIndex::new(3)), 5.0)
    ]);
    Ok(())
}

// --- [STEADY_STATE]

#[test]
fn steady_boundary_only_network_returns_prescribed_temperatures() -> Result<(), Failure> {
    let network = thermal_network([Node::Boundary, Node::Boundary], [(0, 1, 3.0)])?;
    let prescribed = temperatures([300.0, 340.0]);
    let result = network.steady(Time::new::<second>(0.0), |_, values| values.copy_from_slice(&prescribed), |_, _| ())?;
    assert_eq!(result.as_slice(), &prescribed);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config { cases: 32, ..proptest::test_runner::Config::default() })]
fn connected_thermal_graph_obeys_kirchhoff_and_maximum_principle(
    #[strategy = proptest::collection::vec((0.5_f64..5., 0.5_f64..5.), 2..7)] branches: Vec<(f64, f64)>,
    #[strategy = 270.0_f64..300.] low: f64,
    #[strategy = 310.0_f64..350.] high: f64,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let interior_count = branches.len();
    let nodes = iter::once(Node::Boundary).chain(iter::repeat_n(capacity(5.0), interior_count)).chain(iter::once(Node::Boundary));
    let edges = branches.iter().enumerate().flat_map(|(index, &(chain, cross))| [(index + 1, index + 2, chain), (0, index + 1, cross)]);
    let network = thermal_network(nodes, edges).map_err(Failure::from)?;
    let result = network
        .steady(
            Time::new::<second>(0.0),
            |_, values| {
                values[0] = ThermodynamicTemperature::new::<kelvin>(low);
                values[interior_count + 1] = ThermodynamicTemperature::new::<kelvin>(high);
            },
            |_, _| (),
        )
        .map_err(Failure::from)?;
    prop_assert_eq!(result.len(), interior_count + 2);
    let low_boundary = result[0].get::<kelvin>();
    prop_assert!((low_boundary - low).abs() < 1.0e-10 && (result[interior_count + 1].get::<kelvin>() - high).abs() < 1.0e-10);
    let upstream = iter::once(0.0).chain(branches.iter().map(|&(chain, _)| chain));
    result.array_windows().zip(&branches).zip(upstream).enumerate().try_for_each(|(index, ((window, &(forward, cross)), backward))| {
        let [previous, value, next] = window.map(|temperature| temperature.get::<kelvin>());
        let residual = cross.mul_add(low_boundary - value, forward.mul_add(next - value, backward * (previous - value)));
        prop_assert!(residual.abs() < 1.0e-10, "node {} Kirchhoff residual {}", index + 1, residual);
        prop_assert!(value >= low - 1.0e-10 && value <= high + 1.0e-10);
        Ok(())
    })
}

#[test]
fn steady_series_conduction_with_nonzero_heat() -> Result<(), Failure> {
    let network = thermal_network([Node::Boundary, capacity(2.0), capacity(0.0), Node::Boundary], [(0, 1, 2.0), (1, 2, 4.0), (2, 3, 2.0)])?;
    let result = network.steady(Time::new::<second>(3.0), |_, values| values.copy_from_slice(&temperatures([300.0, 0.0, 0.0, 340.0])), |_, gains| gains[1] = Power::new::<watt>(20.0))?;
    assert_eq!(result.len(), 4);
    iter::zip(&result, [300.0, 322.0, 328.0, 340.0]).for_each(|(value, expected)| assert_abs_diff_eq!(value.get::<kelvin>(), expected, epsilon = 1.0e-10));
    Ok(())
}

#[test]
fn steady_requires_boundary_in_each_component() -> Result<(), Failure> {
    let network = thermal_network([Node::Boundary, capacity(1.0), capacity(2.0), capacity(3.0)], [(0, 1, 1.0), (2, 3, 2.0)])?;
    let result = network.steady(Time::new::<second>(0.0), |_, _| (), |_, _| ());
    assert_matches!(result, Err(DynamicsError::Floating { components }) if components.len().get() == 1
        && components.first().iter().map(|node| node.index()).collect::<BTreeSet<_>>() == BTreeSet::from([2, 3]));
    Ok(())
}

#[test]
fn nonfinite_forcing_reports_both_boundary_and_power_inputs() -> Result<(), Failure> {
    let network = rc_network(5.0, 2.0)?;
    let instant = Time::new::<second>(3.0);
    let result = network.steady(instant, |_, values| values[0] = ThermodynamicTemperature::new::<kelvin>(f64::INFINITY), |_, gains| gains[1] = Power::new::<watt>(f64::NAN));
    assert_matches!(result, Err(DynamicsError::Forcing { time, values }) if time == instant && values.iter().map(|(node, _)| node.index()).eq([0, 1]));
    Ok(())
}

// --- [TRANSIENT_STATE]

#[rstest]
#[case::bdf(Method::Bdf)]
#[case::tr_bdf2(Method::TrBdf2)]
#[case::esdirk(Method::Esdirk34)]
#[case::tsit(Method::Tsit45)]
fn rc_step_response_and_parameter_derivatives(#[case] method: Method) -> Result<(), Failure> {
    let network = rc_network(5.0, 2.0)?;
    let initial = temperatures([330.0, 290.0]);
    let times = [0.0, 0.25, 1.0, 3.0];
    let grid = grid(times)?;
    let sensors = Options { sensors: Some(nev![NodeIndex::new(1), NodeIndex::new(0)]), ..precise() };
    let problem = Network::problem(Cow::Borrowed(&network), Cow::Borrowed(&initial), Time::new::<second>(0.0), |_, _| (), |_, gains| gains[1] = Power::new::<watt>(4.0), sensors)?;
    let (trajectory, sensitivities) = ode::sensitivities(&problem, method, &grid)?;
    let Trajectory { values, stop, .. } = &trajectory;
    let temperatures = &ode::trajectory(&problem, method, &grid)?.values;
    assert_eq!(*stop, None);
    assert_eq!(values.shape(), (2, times.len()));
    assert_eq!(sensitivities.len(), 2);
    times.into_iter().enumerate().for_each(|(column, instant)| {
        let exponent = -0.4 * instant;
        let decay = f64::exp(exponent);
        let rise = f64::exp_m1(exponent);
        let expected = (-42.0_f64).mul_add(rise, 290.0);
        let d_g = (42.0 * instant / 5.0).mul_add(decay, rise);
        let d_c = -42.0 * 2.0 * instant / 25.0 * decay;
        assert_abs_diff_eq!([values[(0, column)], temperatures[(0, column)]].as_slice(), [expected; 2].as_slice(), epsilon = 3.0e-5);
        assert_abs_diff_eq!(values[(1, column)], 330.0, epsilon = 1.0e-10);
        assert_abs_diff_eq!([sensitivities[0][(0, column)], sensitivities[1][(0, column)]].as_slice(), [d_g, d_c].as_slice(), epsilon = 1.0e-4);
        assert_abs_diff_eq!([sensitivities[0][(1, column)], sensitivities[1][(1, column)]].as_slice(), [0.0; 2].as_slice(), epsilon = 1.0e-10);
    });
    Ok(())
}

#[rstest]
#[case::bdf(Method::Bdf)]
#[case::tr_bdf2(Method::TrBdf2)]
#[case::esdirk(Method::Esdirk34)]
fn series_dae_preserves_flux_balance(#[case] method: Method) -> Result<(), Failure> {
    let network = thermal_network([capacity(6.0), capacity(0.0), Node::Boundary], [(0, 1, 2.0), (1, 2, 6.0)])?;
    let initial = temperatures([280.0, 295.0, 320.0]);
    let instants = [0.0, 0.25, 1.0, 2.0];
    let problem = Network::problem(Cow::Borrowed(&network), Cow::Borrowed(&initial), Time::new::<second>(0.0), |_, _| (), |_, _| (), precise())?;
    let values = &ode::trajectory(&problem, method, &grid(instants)?)?.values;
    assert_eq!(values.shape(), (3, instants.len()));
    iter::zip(values.column_iter(), instants).for_each(|(column, instant)| {
        let expected = 40.0_f64.mul_add(-f64::exp(-0.25 * instant), 320.0);
        let (mass, junction, boundary) = (column[0], column[1], column[2]);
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
    let network = thermal_network([capacity(0.0001), Node::Boundary, capacity(100.0)], [(0, 1, 1.0), (2, 1, 1.0)])?;
    let initial = temperatures([280.0, 330.0, 290.0]);
    let times = [0.0, 0.0001, 0.01, 10.0, 100.0];
    let problem = Network::problem(Cow::Borrowed(&network), Cow::Borrowed(&initial), Time::new::<second>(0.0), |_, _| (), |_, _| (), precise())?;
    let values = &ode::trajectory(&problem, method, &grid(times)?)?.values;
    assert_eq!(values.shape(), (3, times.len()));
    iter::zip(values.column_iter(), times).for_each(|(column, instant)| {
        assert_abs_diff_eq!(column[0], 50.0_f64.mul_add(-f64::exp(-instant / 0.0001), 330.0), epsilon = 1.0e-4);
        assert_abs_diff_eq!(column[2], 40.0_f64.mul_add(-f64::exp(-instant / 100.0), 330.0), epsilon = 1.0e-4);
    });
    Ok(())
}

#[test]
fn boundary_only_network_has_no_transient_state() -> Result<(), Failure> {
    let network = thermal_network([Node::Boundary, Node::Boundary], [(0, 1, 3.0)])?;
    let initial = temperatures([300.0, 330.0]);
    assert_matches!(Network::problem(Cow::Borrowed(&network), Cow::Borrowed(&initial), Time::new::<second>(0.0), |_, _| (), |_, _| (), precise()).map(drop), Err(DynamicsError::State { nodes: 2 }));
    Ok(())
}

#[test]
fn invalid_settings_are_accumulated() -> Result<(), Failure> {
    let network = rc_network(1.0, 1.0)?;
    let initial = temperatures([300.0, f64::NAN]);
    let options = Options {
        rtol: Some(-1.0),
        atol: Some(TemperatureInterval::new::<temperature_interval::kelvin>(0.0)),
        sens_rtol: Some(f64::INFINITY),
        sens_atol: Some(TemperatureInterval::new::<temperature_interval::kelvin>(-1.0)),
        sensors: Some(nev![NodeIndex::new(2)]),
    };
    let refused = Network::problem(Cow::Borrowed(&network), Cow::Borrowed(&initial), Time::new::<second>(0.0), |_, _| (), |_, _| (), options);
    assert_matches!(refused.err(), Some(DynamicsError::Settings { settings }) if settings.len().get() == 6
        && settings.iter().any(|setting| matches!(setting, Setting::InitialTemperature { node } if node.index() == 1))
        && settings.iter().any(|setting| matches!(setting, Setting::RelativeTolerance { quantity: Quantity::State, .. }))
        && settings.iter().any(|setting| matches!(setting, Setting::AbsoluteTolerance { quantity: Quantity::State, .. }))
        && settings.iter().any(|setting| matches!(setting, Setting::RelativeTolerance { quantity: Quantity::Sensitivity, .. }))
        && settings.iter().any(|setting| matches!(setting, Setting::AbsoluteTolerance { quantity: Quantity::Sensitivity, .. }))
        && settings.iter().any(|setting| matches!(setting, Setting::Sensor { sensor, nodes: 2 } if sensor.index() == 2)));
    Ok(())
}

#[test]
fn wrong_initial_size_reports_expected_and_found() -> Result<(), Failure> {
    let network = rc_network(1.0, 1.0)?;
    let initial = temperatures([300.0]);
    assert_matches!(
        Network::problem(Cow::Borrowed(&network), Cow::Borrowed(&initial), Time::new::<second>(0.0), |_, _| (), |_, _| (), precise()).map(drop),
        Err(DynamicsError::Initial { nodes: 2, found: 1 })
    );
    Ok(())
}

// --- [ADJOINT_SENSITIVITIES]

#[rstest]
#[case::bdf(Method::Bdf)]
#[case::tr_bdf2(Method::TrBdf2)]
#[case::esdirk(Method::Esdirk34)]
#[case::tsit(Method::Tsit45)]
fn adjoint_discrete_temperature_objectives(#[case] method: Method) -> Result<(), Failure> {
    let network = rc_network(5.0, 2.0)?;
    let initial = temperatures([330.0, 290.0]);
    let times = [0.0, 1.0, 3.0];
    let problem = Network::problem(Cow::Borrowed(&network), Cow::Borrowed(&initial), Time::new::<second>(0.0), |_, _| (), |_, _| (), precise())?;
    let (_, gradient) = ode::gradient(&problem, method, &grid(times)?, Some(10), |_| {
        vec![DMatrix::from_row_slice(2, 3, &[0.0, 3.0, -1.0, 0.0, 1.0, 2.0]), DMatrix::from_row_slice(2, 3, &[0.0, 0.0, 0.0, 0.0, 1.0, -1.0])]
    })?;
    let first = 40.0 * f64::exp(-0.4) / 5.0;
    let at_three = 120.0 * f64::exp(-1.2) / 5.0;
    assert_eq!(gradient.shape(), (2, 2));
    iter::zip(gradient.column_iter(), [2.0_f64.mul_add(at_three, first), first - at_three]).for_each(|(lane, conductance)| {
        assert_abs_diff_eq!(lane[0], conductance, epsilon = 3.0e-3);
        assert_abs_diff_eq!(lane[1], -0.4 * conductance, epsilon = 3.0e-3);
    });
    Ok(())
}

#[test]
fn adjoint_quadratic_cost_derivative_agrees_with_perturbed_trajectories() -> Result<(), Failure> {
    let initial = temperatures([350.0, 290.0]);
    let network = rc_network(4.0, 3.0)?;
    let grid = grid([0.0, 1.0, 2.0])?;
    let make_problem = || Network::problem(Cow::Borrowed(&network), Cow::Borrowed(&initial), Time::new::<second>(0.0), |_, _| (), |_, _| (), precise());

    let (forward, sensitivity) = ode::sensitivities(&make_problem()?, Method::Bdf, &grid)?;
    let mut adjoint = make_problem()?;
    adjoint.param_rtol = Some(1.0e-12);
    adjoint.adjoint_rtol = Some(1.0e-12);
    adjoint.param_atol = Some(FaerVec::from_element(2, 1.0e-12, *adjoint.context()));
    let objective = [((1, 1), 315.0, 1.0), ((1, 2), 330.0, 2.0)];
    let cotangent = |values: &DMatrix<f64>| {
        let mut derivative = DMatrix::zeros(values.nrows(), values.ncols());
        objective.into_iter().for_each(|(sample, target, weight)| derivative[sample] = 2.0 * weight * (values[sample] - target));
        derivative
    };
    let (trajectory, gradient) = ode::gradient(&adjoint, Method::Bdf, &grid, None, |trajectory| vec![cotangent(&trajectory.values)])?;
    let outputs = &forward.values;
    assert_abs_diff_eq!(outputs[(1, 2)], trajectory.values[(1, 2)], epsilon = 1.0e-6);

    let cost = |values: &DMatrix<f64>| objective.into_iter().map(|(sample, target, weight)| weight * (values[sample] - target).powi(2)).sum::<f64>();
    let perturbation = 0.001;
    let design = DMatrix::from_column_slice(2, 4, &[3.0 + perturbation, 4.0, 3.0 - perturbation, 4.0, 3.0, 4.0 + perturbation, 3.0, 4.0 - perturbation]);
    let costs = ode::sweep(make_problem, |scenario| ode::trajectory(scenario, Method::Bdf, &grid).map(|result| cost(&result.values)), design.as_view()).into_iter().collect::<Result<Vec<_>, _>>()?;
    let forward_cotangent = cotangent(outputs);
    let derivative = sensitivity.iter().map(|lane| forward_cotangent.dot(lane)).collect::<Vec<_>>();
    let finite_difference = costs.as_chunks::<2>().0.iter().map(|&[upper, lower]| (upper - lower) / (2.0 * perturbation)).collect::<Vec<_>>();
    assert_relative_eq!(gradient.as_slice(), derivative.as_slice(), max_relative = 1.0e-6);
    assert_abs_diff_eq!(gradient.as_slice(), finite_difference.as_slice(), epsilon = 3.0e-3);
    Ok(())
}

#[rstest]
#[case::missing(vec![], |error| assert_matches!(error, DynamicsError::Cotangents { found: 0, integrated: None }))]
#[case::invalid_lanes(
    vec![DMatrix::zeros(2, 1), DMatrix::zeros(2, 2), DMatrix::from_element(2, 2, f64::NAN)],
    |error| assert_matches!(error, DynamicsError::CotangentValues { lanes, shape: (2, 2) } if lanes.iter().copied().eq([0, 2])),
)]
fn adjoint_reports_invalid_discrete_objectives(#[case] cotangents: Vec<DMatrix<f64>>, #[case] refused: fn(DynamicsError)) -> Result<(), Failure> {
    let network = rc_network(5.0, 2.0)?;
    let problem = Network::problem(Cow::Borrowed(&network), Cow::Borrowed(&temperatures([330.0, 290.0])), Time::new::<second>(0.0), |_, _| (), |_, _| (), precise())?;
    refused(ode::gradient(&problem, Method::Bdf, &grid([0.0, 1.0])?, None, |_| cotangents).err().ok_or(Location::caller())?);
    Ok(())
}

// --- [PARAMETER_SWEEPS]

#[test]
fn sweep_preserves_design_order_and_rebuilds_capacity_scaling() -> Result<(), Failure> {
    let design = DMatrix::from_column_slice(2, 4, &[2.0, 5.0, 3.0, 6.0, 9.0, 3.0, 7.0, 10.0]);
    let values = rc_sweep(design.as_view())?.into_iter().map(|output| output.map(|trajectory| trajectory.values[(1, 1)])).collect::<Result<Vec<_>, _>>()?;
    let expected = [0.4, 0.5, 3.0, 0.7].map(|rate| 40.0_f64.mul_add(-f64::exp(-rate), 330.0));
    assert_abs_diff_eq!(values.as_slice(), expected.as_slice(), epsilon = 1.0e-4);
    Ok(())
}

#[test]
fn sweep_refuses_dimension_mismatch_before_solver() -> Result<(), Failure> {
    let design = DMatrix::from_column_slice(1, 2, &[2.0, 3.0]);
    assert_matches!(rc_sweep(design.as_view())?.as_slice(), [Err(DynamicsError::Parameters { expected: 2, found: 1 }), Err(DynamicsError::Parameters { expected: 2, found: 1 })]);
    Ok(())
}

#[test]
fn sweep_reports_invalid_design_lanes_without_discarding_other_scenarios() -> Result<(), Failure> {
    let design = DMatrix::from_column_slice(2, 3, &[f64::NAN, 5.0, 3.0, 6.0, f64::INFINITY, f64::NAN]);
    let outputs = rc_sweep(design.as_view())?;
    let (first, result, last) = match &outputs {
        [Err(DynamicsError::Design { column: 0, rows: first }), Ok(result), Err(DynamicsError::Design { column: 2, rows: last })] => Ok((first, result, last)),
        _ => Err(Location::caller()),
    }?;
    assert_eq!((first.as_ref().as_slice(), last.as_ref().as_slice()), ([0].as_slice(), [0, 1].as_slice()));
    assert_abs_diff_eq!(result.values[(1, 1)], 40.0_f64.mul_add(-f64::exp(-0.5), 330.0), epsilon = 1.0e-4);
    Ok(())
}
