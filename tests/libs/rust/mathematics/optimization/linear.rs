use core::assert_matches;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use good_lp::{SolutionStatus, constraint, highs, variable};
use itertools::iproduct;
use nalgebra::{DMatrix, Matrix3x2, matrix, vector};
use rasm_optimization::linear::{Coverage, Integrality, Resource, allocation};
use rasm_optimization::{Input, OptimizeError};
use rstest::rstest;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

fn transport_costs() -> Matrix3x2<f64> { Matrix3x2::new(1.0, 7.0, 4.0, 5.0, 8.0, 2.0) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [TRANSPORTATION]

#[rstest]
#[case::continuous(Integrality::Continuous)]
#[case::binary(Integrality::Binary)]
fn totally_unimodular_transport_matches_exhaustive_assignments(#[case] integrality: Integrality) -> Result<(), Failure> {
    let transport_costs = transport_costs();
    let demands = Matrix3x2::repeat(1.0);
    let capacities = vector![1_u8, 2];
    let (items, sites) = transport_costs.shape();

    let (oracle, cost) = iproduct!(0..sites, 0..sites, 0..sites)
        .map(<[usize; 3]>::from)
        .filter(|assignment| capacities.iter().enumerate().all(|(site, &capacity)| assignment.iter().filter(|&&assigned| assigned == site).count() <= usize::from(capacity)))
        .map(|assignment| {
            let objective = assignment.iter().enumerate().map(|(item, &site)| transport_costs[(item, site)]).sum::<f64>();
            (assignment, objective)
        })
        .min_by(|(_, left), (_, right)| left.total_cmp(right))
        .ok_or(Location::caller())?;
    let shares = DMatrix::from_fn(items, sites, |item, site| f64::from(oracle[item] == site));

    let capacities = capacities.map(f64::from);
    let resource = Resource { demands: demands.as_view(), capacities: capacities.as_view() };
    let result = allocation(transport_costs.as_view(), &[resource], Coverage::try_new((1.0..=1.0).into())?, integrality, highs, |_, _| Default::default(), Ok)?;
    assert_matches!(result.status, SolutionStatus::Optimal);
    assert_eq!(result.shares.shape(), shares.shape());
    assert_abs_diff_eq!(result.shares.as_slice(), shares.as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(result.objective, cost, epsilon = 1.0e-9);
    assert_eq!(result.duals.is_some(), integrality == Integrality::Continuous);
    Ok(())
}

#[test]
fn transportation_lp_has_primal_and_dual_optimum() -> Result<(), Failure> {
    let transport_costs = transport_costs();
    let demands = Matrix3x2::repeat(1.0);
    let capacities = vector![0.5, 1.0];
    let amount = Coverage::try_new((0.5..=0.5).into())?;
    let resource = Resource { demands: demands.as_view(), capacities: capacities.as_view() };
    let solved = allocation(transport_costs.as_view(), &[resource], amount, Integrality::Continuous, highs, |_, _| Default::default(), Ok)?;
    assert_matches!(solved.status, SolutionStatus::Optimal);
    assert_eq!(solved.shares.shape(), transport_costs.shape());
    assert_abs_diff_eq!(solved.shares.as_slice(), matrix![0.5, 0.0; 0.0, 0.5; 0.0, 0.5].as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(solved.objective, 4.0, epsilon = 1.0e-9);
    let duals = solved.duals.ok_or(Location::caller())?;
    assert!(duals.capacities.iter().all(|&price| price <= 1.0e-9), "capacity prices in a minimization: {:?}", duals.capacities);
    let dual_objective = amount.start.mul_add(duals.coverage.sum(), duals.capacities.row(0).dot(&capacities.transpose()));
    let reduced = Matrix3x2::from_fn(|row, col| transport_costs[(row, col)] - duals.coverage[row] - duals.capacities[(0, col)]);
    assert!(reduced.iter().all(|&gap| gap >= -1.0e-9), "dual feasibility: {reduced:?}");
    assert_abs_diff_eq!(solved.shares.dot(&reduced), 0.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!(dual_objective, solved.objective, epsilon = 1.0e-9);
    Ok(())
}

// --- [COVERAGE]

#[test]
fn coverage_requires_an_allowed_share_for_each_item() -> Result<(), Failure> {
    let costs = matrix![1.0, f64::NAN; f64::NAN, f64::INFINITY];
    let outcome = allocation(costs.as_view(), &[], Coverage::try_new((1.0..=1.0).into())?, Integrality::Binary, highs, |_, _| Default::default(), Ok);
    assert_matches!(outcome, Err(errors) if matches!(errors.first(), OptimizeError::Item { item: 1 }));
    Ok(())
}

#[rstest]
#[case::missing_cost(f64::NAN, 0.0)]
#[case::infinite_cost(f64::INFINITY, 0.0)]
#[case::missing_demand(-100.0, f64::NAN)]
#[case::infinite_demand(-100.0, f64::INFINITY)]
fn forbidden_cell_cannot_be_used_even_when_cheap(#[case] cost: f64, #[case] demand: f64) -> Result<(), Failure> {
    let costs = matrix![cost, 8.0];
    let demands = matrix![demand, 1.0];
    let capacities = vector![1.0, 1.0];
    let resource = Resource { demands: demands.as_view(), capacities: capacities.as_view() };
    let solved = allocation(costs.as_view(), &[resource], Coverage::try_new((1.0..=1.0).into())?, Integrality::Continuous, highs, |_, _| Default::default(), Ok)?;
    assert_eq!(solved.shares.shape(), costs.shape());
    assert_abs_diff_eq!(solved.shares.as_slice(), [0.0, 1.0].as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(solved.objective, 8.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn infinite_upper_coverage_permits_every_profitable_share() -> Result<(), Failure> {
    let costs = matrix![-2.0, -1.0];
    let solved = allocation(costs.as_view(), &[], Coverage::try_new((0.0..=f64::INFINITY).into())?, Integrality::Continuous, highs, |_, _| Default::default(), Ok)?;
    assert_eq!(solved.shares.shape(), costs.shape());
    assert_abs_diff_eq!(solved.shares.as_slice(), [1.0, 1.0].as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(solved.objective, -3.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn zero_required_coverage_can_omit_forbidden_items() -> Result<(), Failure> {
    let costs = matrix![-2.0, 4.0; f64::NAN, f64::INFINITY];
    let solved = allocation(costs.as_view(), &[], Coverage::try_new((0.0..=1.0).into())?, Integrality::Binary, highs, |_, _| Default::default(), Ok)?;
    assert_eq!(solved.shares.shape(), costs.shape());
    assert_abs_diff_eq!(solved.shares.as_slice(), matrix![1.0, 0.0; 0.0, 0.0].as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(solved.objective, -2.0, epsilon = 1.0e-9);
    Ok(())
}

// --- [CONSTRAINTS]

#[test]
fn model_can_add_variables_and_binding_constraints() -> Result<(), Failure> {
    let costs = matrix![1.0, 10.0];
    let solved = allocation(
        costs.as_view(),
        &[],
        Coverage::try_new((1.0..=1.0).into())?,
        Integrality::Continuous,
        highs,
        |variables, shares| {
            let penalty = variables.add(variable().min(0.0));
            (20.0 * penalty, vec![constraint!(penalty >= shares[(0, 0)] - 0.25)])
        },
        Ok,
    )?;
    assert_eq!(solved.shares.shape(), costs.shape());
    assert_abs_diff_eq!(solved.shares.as_slice(), [0.25, 0.75].as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(solved.variables.as_slice(), [0.0].as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(solved.objective, 7.75, epsilon = 1.0e-9);
    let duals = solved.duals.ok_or(Location::caller())?;
    assert_abs_diff_eq!(duals.constraints.as_slice(), [9.0].as_slice(), epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn resource_shape_and_capacities_report_each_offending_input() -> Result<(), Failure> {
    let costs = matrix![1.0, 1.0, 1.0; 1.0, 1.0, 1.0];
    let demands = matrix![1.0, 1.0];
    let capacities = vector![f64::NAN];
    let resource = Resource { demands: demands.as_view(), capacities: capacities.as_view() };
    let outcome = allocation(costs.as_view(), &[resource], Coverage::try_new((1.0..=1.0).into())?, Integrality::Continuous, highs, |_, _| Default::default(), Ok);
    assert_matches!(outcome, Err(errors) if errors.len().get() == 4
        && errors.iter().any(|err| matches!(err, OptimizeError::Shape { input: Input::DemandRows { resource: 0 }, expected: 2, found: 1 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Shape { input: Input::DemandColumns { resource: 0 }, expected: 3, found: 2 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Shape { input: Input::Capacities { resource: 0 }, expected: 3, found: 1 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Entry { input: Input::Capacities { resource: 0 }, index: 0 })));
    Ok(())
}
