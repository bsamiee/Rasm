use core::assert_matches;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use good_lp::{Expression, SolutionStatus, constraint, highs, variable};
use nalgebra::{DMatrix, DVector};
use rasm_optimization::{Coverage, Input, Integrality, OptimizeError, Resource, allocation};
use rstest::rstest;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn transportation_lp_has_primal_and_dual_optimum() -> Result<(), Failure> {
    let costs = DMatrix::from_row_slice(3, 2, &[1.0, 7.0, 4.0, 5.0, 8.0, 2.0]);
    let demands = DMatrix::from_element(3, 2, 1.0);
    let capacities = DVector::from_vec(vec![0.5, 1.0]);
    let amount = Coverage::try_new(RangeInclusive { start: 0.5, last: 0.5 })?;
    let solved =
        allocation(costs.as_view(), &[Resource { demands: demands.as_view(), capacities: capacities.as_view() }], amount, Integrality::Continuous, highs, |_, _| (Expression::default(), vec![]), Ok)?;
    assert_matches!(solved.status, SolutionStatus::Optimal);
    assert_eq!(solved.shares.shape(), (3, 2));
    assert_abs_diff_eq!(solved.shares.as_slice(), [0.5, 0.0, 0.0, 0.0, 0.5, 0.5].as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(solved.objective, 4.0, epsilon = 1.0e-9);
    let duals = solved.duals.ok_or(Failure::Missing(Missing::LpShadowPrices))?;
    assert!(duals.capacities.iter().all(|&price| price <= 1.0e-9), "capacity prices in a minimization: {:?}", duals.capacities);
    let dual_objective = 0.5_f64.mul_add(duals.coverage.sum(), duals.capacities.row(0).dot(&capacities.transpose()));
    let reduced = DMatrix::from_fn(3, 2, |row, col| costs[(row, col)] - duals.coverage[row] - duals.capacities[(0, col)]);
    assert!(reduced.iter().all(|&gap| gap >= -1.0e-9), "dual feasibility: {reduced:?}");
    assert_abs_diff_eq!(solved.shares.component_mul(&reduced).sum(), 0.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!(dual_objective, solved.objective, epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::continuous(Integrality::Continuous)]
#[case::binary(Integrality::Binary)]
fn totally_unimodular_transport_matches_exhaustive_assignments(#[case] integrality: Integrality) -> Result<(), Failure> {
    let costs = DMatrix::from_row_slice(3, 2, &[1.0, 7.0, 4.0, 5.0, 8.0, 2.0]);
    let demands = DMatrix::from_element(3, 2, 1.0);
    let capacities = DVector::from_vec(vec![1.0, 2.0]);
    let feasible =
        (0..2_usize).flat_map(|first| (0..2).flat_map(move |second| (0..2).map(move |third| [first, second, third]))).filter(|assignment| assignment.iter().filter(|&&site| site == 0).count() == 1);
    let (oracle, cost) = feasible
        .map(|assignment| {
            let objective = assignment.iter().enumerate().map(|(item, &site)| costs[(item, site)]).sum::<f64>();
            (assignment, objective)
        })
        .min_by(|(_, left), (_, right)| left.total_cmp(right))
        .ok_or(Failure::Missing(Missing::FeasibleAssignments))?;
    let shares = DMatrix::from_fn(3, 2, |item, site| f64::from(oracle[item] == site));
    let result = allocation(
        costs.as_view(),
        &[Resource { demands: demands.as_view(), capacities: capacities.as_view() }],
        Coverage::try_new(RangeInclusive { start: 1.0, last: 1.0 })?,
        integrality,
        highs,
        |_, _| (Expression::default(), vec![]),
        Ok,
    )?;
    assert_matches!(result.status, SolutionStatus::Optimal);
    assert_eq!(result.shares.shape(), shares.shape());
    assert_abs_diff_eq!(result.shares.as_slice(), shares.as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(result.objective, cost, epsilon = 1.0e-9);
    match integrality {
        Integrality::Continuous => assert_matches!(result.duals, Some(_)),
        Integrality::Binary => assert_matches!(result.duals, None),
    }
    Ok(())
}

#[rstest]
#[case::missing_cost(f64::NAN, 0.0)]
#[case::infinite_cost(f64::INFINITY, 0.0)]
#[case::missing_demand(-100.0, f64::NAN)]
#[case::infinite_demand(-100.0, f64::INFINITY)]
fn forbidden_cell_cannot_be_used_even_when_cheap(#[case] cost: f64, #[case] demand: f64) -> Result<(), Failure> {
    let costs = DMatrix::from_row_slice(1, 2, &[cost, 8.0]);
    let demands = DMatrix::from_row_slice(1, 2, &[demand, 1.0]);
    let capacities = DVector::from_vec(vec![1.0, 1.0]);
    let solved = allocation(
        costs.as_view(),
        &[Resource { demands: demands.as_view(), capacities: capacities.as_view() }],
        Coverage::try_new(RangeInclusive { start: 1.0, last: 1.0 })?,
        Integrality::Continuous,
        highs,
        |_, _| (Expression::default(), vec![]),
        Ok,
    )?;
    assert_eq!(solved.shares.shape(), (1, 2));
    assert_abs_diff_eq!(solved.shares.as_slice(), [0.0, 1.0].as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(solved.objective, 8.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn coverage_requires_an_allowed_share_for_each_item() -> Result<(), Failure> {
    let costs = DMatrix::from_row_slice(2, 2, &[1.0, f64::NAN, f64::NAN, f64::INFINITY]);
    let outcome = allocation(costs.as_view(), &[], Coverage::try_new(RangeInclusive { start: 1.0, last: 1.0 })?, Integrality::Binary, highs, |_, _| (Expression::default(), vec![]), Ok);
    assert_matches!(outcome, Err(errors) if matches!(errors.first(), OptimizeError::Item { item: 1 }));
    Ok(())
}

#[test]
fn zero_required_coverage_can_omit_forbidden_items() -> Result<(), Failure> {
    let costs = DMatrix::from_row_slice(2, 2, &[-2.0, 4.0, f64::NAN, f64::INFINITY]);
    let solved = allocation(costs.as_view(), &[], Coverage::try_new(RangeInclusive { start: 0.0, last: 1.0 })?, Integrality::Binary, highs, |_, _| (Expression::default(), vec![]), Ok)?;
    assert_eq!(solved.shares.shape(), (2, 2));
    assert_abs_diff_eq!(solved.shares.as_slice(), [1.0, 0.0, 0.0, 0.0].as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(solved.objective, -2.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn infinite_upper_coverage_permits_every_profitable_share() -> Result<(), Failure> {
    let costs = DMatrix::from_row_slice(1, 2, &[-2.0, -1.0]);
    let solved = allocation(costs.as_view(), &[], Coverage::try_new(RangeInclusive { start: 0.0, last: f64::INFINITY })?, Integrality::Continuous, highs, |_, _| (Expression::default(), vec![]), Ok)?;
    assert_eq!(solved.shares.shape(), (1, 2));
    assert_abs_diff_eq!(solved.shares.as_slice(), [1.0, 1.0].as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(solved.objective, -3.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn model_can_add_variables_and_binding_constraints() -> Result<(), Failure> {
    let costs = DMatrix::from_row_slice(1, 2, &[1.0, 10.0]);
    let solved = allocation(
        costs.as_view(),
        &[],
        Coverage::try_new(RangeInclusive { start: 1.0, last: 1.0 })?,
        Integrality::Continuous,
        highs,
        |variables, shares| {
            let penalty = variables.add(variable().min(0.0));
            (20.0 * penalty, vec![constraint!(penalty >= shares[(0, 0)] - 0.25)])
        },
        Ok,
    )?;
    assert_eq!(solved.shares.shape(), (1, 2));
    assert_abs_diff_eq!(solved.shares.as_slice(), [0.25, 0.75].as_slice(), epsilon = 1.0e-9);
    assert_eq!(solved.variables.len(), 1);
    assert_abs_diff_eq!(solved.variables[0], 0.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!(solved.objective, 7.75, epsilon = 1.0e-9);
    let duals = solved.duals.ok_or(Failure::Missing(Missing::ModelDualPrices))?;
    assert_eq!(duals.constraints.len(), 1);
    assert_abs_diff_eq!(duals.constraints[0], 9.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn resource_shape_and_capacities_report_each_offending_input() -> Result<(), Failure> {
    let costs = DMatrix::from_row_slice(2, 3, &[1.0; 6]);
    let demands = DMatrix::from_row_slice(1, 2, &[1.0, 1.0]);
    let capacities = DVector::from_vec(vec![f64::NAN]);
    let outcome = allocation(
        costs.as_view(),
        &[Resource { demands: demands.as_view(), capacities: capacities.as_view() }],
        Coverage::try_new(RangeInclusive { start: 1.0, last: 1.0 })?,
        Integrality::Continuous,
        highs,
        |_, _| (Expression::default(), vec![]),
        Ok,
    );
    assert_matches!(outcome, Err(errors) if errors.len().get() == 4
        && errors.iter().any(|err| matches!(err, OptimizeError::Shape { input: Input::DemandRows { resource: 0 }, expected: 2, found: 1 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Shape { input: Input::DemandColumns { resource: 0 }, expected: 3, found: 2 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Shape { input: Input::Capacities { resource: 0 }, expected: 3, found: 1 }))
        && errors.iter().any(|err| matches!(err, OptimizeError::Entry { input: Input::Capacities { resource: 0 }, index: 0 })));
    Ok(())
}
