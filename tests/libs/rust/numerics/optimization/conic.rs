use core::f64::consts::{E, SQRT_2};
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use clarabel::algebra::CscMatrix;
use clarabel::solver::SupportedConeT::{ExponentialConeT, GenPowerConeT, NonnegativeConeT, PSDTriangleConeT, PowerConeT, SecondOrderConeT, ZeroConeT};
use clarabel::solver::{DefaultSettings, DefaultSolution, SolverStatus, SupportedConeT};
use nalgebra::{DMatrix, DVector, Matrix2, Vector2};
use nonempty_collections::{IntoNonEmptyIterator as _, NonEmptyIterator as _};
use rasm_optimization::{Block, Input, OptimizeError, Refusal, Update, solve};
use rstest::rstest;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn solved(quadratic: Option<&CscMatrix<f64>>, linear: &[f64], blocks: &[Block]) -> Result<DefaultSolution<f64>, Failure> {
    let (base, remaining) = solve(DefaultSettings::default(), |_| false, quadratic, linear, blocks, &[])?.into_nonempty_iter().next();
    assert_eq!(remaining.len(), 0, "a solve with no updates has only its base solution");
    Ok(base?)
}

#[rstest]
#[case::symmetric(CscMatrix::from(&[[4.0, 1.0], [1.0, 2.0]]))]
#[case::upper_triangle(CscMatrix::from(&[[4.0, 1.0], [0.0, 2.0]]))]
fn quadratic_program_satisfies_kkt(#[case] stored_quadratic: CscMatrix<f64>) -> Result<(), Failure> {
    let equality = Block::new(ZeroConeT(1), CscMatrix::from(&[[1.0, 1.0]]), vec![1.0])?;
    let nonnegative = Block::new(NonnegativeConeT(2), CscMatrix::from(&[[-1.0, 0.0], [0.0, -1.0]]), vec![0.0, 0.0])?;
    let solution = solved(Some(&stored_quadratic), &[-6.0, -2.0], &[equality, nonnegative])?;
    let quadratic = Matrix2::new(4.0, 1.0, 1.0, 2.0);
    let linear = Vector2::new(-6.0, -2.0);
    let matrix = DMatrix::from_row_slice(3, 2, &[1.0, 1.0, -1.0, 0.0, 0.0, -1.0]);
    let rhs = DVector::from_vec(vec![1.0, 0.0, 0.0]);
    let x = Vector2::from_column_slice(&solution.x);
    let slacks = DVector::from_vec(solution.s);
    let duals = DVector::from_vec(solution.z);
    assert_abs_diff_eq!(x.as_slice(), [1.0, 0.0].as_slice(), epsilon = 1.0e-7);
    assert_abs_diff_eq!((&matrix * x + &slacks).as_slice(), rhs.as_slice(), epsilon = 1.0e-7);
    assert_abs_diff_eq!(slacks[0], 0.0, epsilon = 1.0e-7);
    assert!(slacks.rows(1, 2).iter().all(|&slack| slack >= -1.0e-7), "primal nonnegative cone: {slacks:?}");
    assert!(duals.rows(1, 2).iter().all(|&dual| dual >= -1.0e-7), "dual nonnegative cone: {duals:?}");
    assert_abs_diff_eq!((quadratic * x + linear + matrix.transpose() * &duals).as_slice(), [0.0, 0.0].as_slice(), epsilon = 1.0e-7);
    assert_abs_diff_eq!(slacks.dot(&duals), 0.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.obj_val, -4.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.obj_val_dual, -4.0, epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn second_order_cone_projects_onto_sphere() -> Result<(), Failure> {
    let ball = Block::new(SecondOrderConeT(3), CscMatrix::from(&[[0.0, 0.0], [-1.0, 0.0], [0.0, -1.0]]), vec![1.0, 0.0, 0.0])?;
    let quadratic = CscMatrix::from(&[[2.0, 0.0], [0.0, 2.0]]);
    let solution = solved(Some(&quadratic), &[-6.0, -8.0], &[ball])?;
    let point = Vector2::new(3.0, 4.0);
    assert_abs_diff_eq!(solution.x.as_slice(), point.normalize().as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(solution.obj_val, -9.0, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn semidefinite_epigraph_finds_largest_eigenvalue() -> Result<(), Failure> {
    let matrix = Matrix2::new(2.0, 1.0, 1.0, 4.0);
    let psd = Block::new(PSDTriangleConeT(2), CscMatrix::from(&[[-1.0], [0.0], [-1.0]]), vec![-2.0, -SQRT_2, -4.0])?;
    let solution = solved(None, &[1.0], &[psd])?;
    let eigenvalue = matrix.symmetric_eigen().eigenvalues.max();
    assert_abs_diff_eq!(solution.x[0], eigenvalue, epsilon = 1.0e-6);
    assert_abs_diff_eq!(solution.obj_val, eigenvalue, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn exponential_cone_encodes_logarithm() -> Result<(), Failure> {
    let exponential = Block::new(ExponentialConeT(), CscMatrix::from(&[[-1.0], [0.0], [0.0]]), vec![0.0, 1.0, E])?;
    let solution = solved(None, &[-1.0], &[exponential])?;
    assert_abs_diff_eq!(solution.x[0], 1.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.obj_val, -1.0, epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn power_cone_maximizes_weighted_geometric_mean() -> Result<(), Failure> {
    let alpha = 0.75_f64;
    let power = Block::new(PowerConeT(alpha), CscMatrix::from(&[[-1.0, 0.0, 0.0], [0.0, -1.0, 0.0], [0.0, 0.0, -1.0]]), vec![0.0; 3])?;
    let budget = Block::new(ZeroConeT(1), CscMatrix::from(&[[1.0, 1.0, 0.0]]), vec![1.0])?;
    let solution = solved(None, &[0.0, 0.0, -1.0], &[power, budget])?;
    let peak = alpha.powf(alpha) * (1.0 - alpha).powf(1.0 - alpha);
    assert_abs_diff_eq!(solution.x[0], alpha, epsilon = 1.0e-4);
    assert_abs_diff_eq!(solution.x[1], 1.0 - alpha, epsilon = 1.0e-4);
    assert_abs_diff_eq!(solution.x[2], peak, epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn generalized_power_cone_bounds_vector_norm() -> Result<(), Failure> {
    let power = Block::new(GenPowerConeT(vec![0.25, 0.75], 2), CscMatrix::from(&[[-1.0, 0.0, 0.0, 0.0], [0.0, -1.0, 0.0, 0.0], [0.0, 0.0, -1.0, 0.0], [0.0, 0.0, 0.0, -1.0]]), vec![0.0; 4])?;
    let budget = Block::new(ZeroConeT(1), CscMatrix::from(&[[1.0, 1.0, 0.0, 0.0]]), vec![1.0])?;
    let solution = solved(None, &[0.0, 0.0, -3.0, -4.0], &[power, budget])?;
    let peak = 0.25_f64.powf(0.25) * 0.75_f64.powf(0.75);
    assert_abs_diff_eq!(solution.x[0], 0.25, epsilon = 1.0e-4);
    assert_abs_diff_eq!(solution.x[1], 0.75, epsilon = 1.0e-4);
    assert_abs_diff_eq!(solution.x[2], 0.6 * peak, epsilon = 1.0e-6);
    assert_abs_diff_eq!(solution.x[3], 0.8 * peak, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn infeasible_constraints_return_farkas_certificate() -> Result<(), Failure> {
    let constraints = Block::new(NonnegativeConeT(2), CscMatrix::from(&[[1.0], [-1.0]]), vec![0.0, -1.0])?;
    let outcome = solve(DefaultSettings::default(), |_| false, None, &[0.0], &[constraints], &[])?;
    assert_matches!(outcome.first(), Err(errors) if matches!(errors.first(), OptimizeError::Conic { solution }
        if solution.status == SolverStatus::PrimalInfeasible
            && solution.z[0] >= 0.0 && solution.z[1] >= 0.0
            && (solution.z[0] - solution.z[1]).abs() <= 1e-7
            && solution.z[1] > 0.0));
    Ok(())
}

#[test]
fn unbounded_objective_returns_improving_ray() -> Result<(), Failure> {
    let constraints = Block::new(NonnegativeConeT(1), CscMatrix::from(&[[-1.0]]), vec![0.0])?;
    let outcome = solve(DefaultSettings::default(), |_| false, None, &[-1.0], &[constraints], &[])?;
    assert_matches!(outcome.first(), Err(errors) if matches!(errors.first(), OptimizeError::Conic { solution }
        if solution.status == SolverStatus::DualInfeasible
            && solution.x[0] > 0.0 && solution.s[0] >= 0.0
            && (solution.s[0] - solution.x[0]).abs() <= 1e-7));
    Ok(())
}

#[test]
fn mixed_triangle_requires_every_mirror() {
    let quadratic = CscMatrix::from(&[[4.0, 1.0, 0.0], [0.0, 4.0, 1.0], [0.0, 1.0, 4.0]]);
    let outcome = solve(DefaultSettings::default(), |_| false, Some(&quadratic), &[1.0, 1.0, 1.0], &[], &[]);
    assert_matches!(outcome, Err(errors) if errors.iter().any(|err| matches!(err, OptimizeError::Quadratic { row: 0, column: 1 })));
}

#[test]
fn empty_linear_update_retains_previous_objective() -> Result<(), Failure> {
    let quadratic = CscMatrix::from(&[[2.0]]);
    let block = |upper| Block::new(NonnegativeConeT(1), CscMatrix::from(&[[1.0]]), vec![upper]);
    let updates = [Update { blocks: vec![block(1.0)?], .. }];
    let warm = solve(DefaultSettings::default(), |_| false, Some(&quadratic), &[-4.0], &[block(3.0)?], &updates)?;
    let outcomes = warm.into_iter().collect::<Result<Vec<_>, _>>()?;
    assert_eq!(outcomes.len(), 2);
    assert_abs_diff_eq!(outcomes[0].x[0], 2.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(outcomes[1].x[0], 1.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(outcomes[1].obj_val, -3.0, epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn sequential_updates_match_cold_programs() -> Result<(), Failure> {
    let base = CscMatrix::from(&[[2.0]]);
    let quadratic = CscMatrix::from(&[[4.0]]);
    let block = |coefficient, upper| Block::new(NonnegativeConeT(1), CscMatrix::from(&[[coefficient]]), vec![upper]);
    let updates = [Update { quadratic: Some(quadratic.clone()), linear: vec![-6.0], blocks: vec![block(2.0, 2.0)?] }, Update { linear: vec![-2.0], .. }, Update { .. }];
    let warm = solve(DefaultSettings::default(), |_| false, Some(&base), &[-4.0], &[block(1.0, 3.0)?], &updates)?.into_iter().collect::<Result<Vec<_>, _>>()?;
    let cold = [
        solved(Some(&base), &[-4.0], &[block(1.0, 3.0)?])?,
        solved(Some(&quadratic), &[-6.0], &[block(2.0, 2.0)?])?,
        solved(Some(&quadratic), &[-2.0], &[block(2.0, 2.0)?])?,
        solved(Some(&quadratic), &[-2.0], &[block(2.0, 2.0)?])?,
    ];
    assert_eq!(warm.len(), cold.len());
    iter::zip(&warm, cold).zip([2.0, 1.0, 0.5, 0.5]).for_each(|((updated, baseline), expected)| {
        assert_abs_diff_eq!(updated.x[0], expected, epsilon = 1.0e-7);
        assert_abs_diff_eq!(updated.x[0], baseline.x[0], epsilon = 1.0e-7);
        assert_abs_diff_eq!(updated.obj_val, baseline.obj_val, epsilon = 1.0e-7);
    });
    Ok(())
}

#[test]
fn unbounded_rhs_removes_that_row_without_losing_other_rows() -> Result<(), Failure> {
    let bounds = Block::new(NonnegativeConeT(2), CscMatrix::from(&[[1.0e30], [-1.0]]), vec![f64::INFINITY, -4.0])?;
    let quadratic = CscMatrix::from(&[[2.0]]);
    let outcomes = solve(DefaultSettings { presolve_enable: false, ..DefaultSettings::default() }, |_| false, Some(&quadratic), &[-6.0], &[bounds], &[])?;
    let (solution, _) = outcomes.into_nonempty_iter().next();
    let solution = solution?;
    assert_abs_diff_eq!(solution.x[0], 4.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.obj_val, -8.0, epsilon = 1.0e-7);
    Ok(())
}

#[rstest]
#[case::zero_rows(ZeroConeT(2), 2, 1, 2)]
#[case::nonnegative_constants(NonnegativeConeT(2), 2, 2, 1)]
#[case::second_order_rows(SecondOrderConeT(3), 3, 2, 3)]
#[case::psd_constants(PSDTriangleConeT(3), 6, 6, 5)]
#[case::exponential_rows(ExponentialConeT(), 3, 2, 3)]
#[case::power_constants(PowerConeT(0.5), 3, 3, 2)]
#[case::generalized_power_rows(GenPowerConeT(vec![0.5, 0.5], 2), 4, 3, 4)]
fn block_dimension_must_match_both_matrix_and_rhs(#[case] cone: SupportedConeT<f64>, #[case] order: usize, #[case] matrix_rows: usize, #[case] constants_count: usize) {
    let outcome = Block::new(cone, CscMatrix::zeros((matrix_rows, 1)), vec![0.0; constants_count]);
    assert_matches!(outcome, Err(OptimizeError::Cone { reason: Refusal::Dimension { rows, constants, expected: Some(expected) }, .. })
        if rows == matrix_rows && constants == constants_count && expected == order);
}

#[rstest]
#[case::zero(PowerConeT(0.0))]
#[case::one(PowerConeT(1.0))]
#[case::nan(PowerConeT(f64::NAN))]
#[case::zero_component(GenPowerConeT(vec![0.0, 1.0], 1))]
#[case::wrong_sum(GenPowerConeT(vec![0.5, 0.6], 1))]
fn block_rejects_invalid_powers(#[case] cone: SupportedConeT<f64>) {
    assert_matches!(Block::new(cone, CscMatrix::zeros((3, 1)), vec![0.0; 3]), Err(OptimizeError::Cone { reason: Refusal::Power, .. }));
}

#[rstest]
#[case::nan(NonnegativeConeT(1), f64::NAN)]
#[case::negative_infinity(NonnegativeConeT(1), f64::NEG_INFINITY)]
#[case::zero_cone_infinity(ZeroConeT(1), f64::INFINITY)]
fn block_rejects_illegal_constant(#[case] cone: SupportedConeT<f64>, #[case] constant: f64) {
    assert_matches!(Block::new(cone, CscMatrix::zeros((1, 1)), vec![constant]), Err(OptimizeError::Cone { reason: Refusal::Constant { index: 0 }, .. }));
}

#[test]
fn solve_rejects_matrix_incompatible_with_variables() -> Result<(), Failure> {
    let constraint = Block::new(ZeroConeT(1), CscMatrix::zeros((1, 1)), vec![0.0])?;
    let outcome = solve(DefaultSettings::default(), |_| false, None, &[0.0, 0.0], &[constraint], &[]);
    assert_matches!(outcome, Err(errors) if matches!(errors.first(), OptimizeError::Shape { input: Input::Block { block: 0 }, expected: 2, found: 1 }));
    Ok(())
}
