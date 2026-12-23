use core::f64::consts::{E, SQRT_2};
use core::{assert_matches, iter};

use approx::{assert_abs_diff_eq, assert_relative_eq};
use clarabel::algebra::{CscMatrix, MatrixMathMut as _};
use clarabel::solver::SupportedConeT::{ExponentialConeT, GenPowerConeT, NonnegativeConeT, PSDTriangleConeT, PowerConeT, SecondOrderConeT, ZeroConeT};
use clarabel::solver::{DefaultSettings, DefaultSolution, DefaultSolver, IPSolver as _, SolverStatus, SupportedConeT};
use nalgebra::{Matrix2, Matrix3x2, Vector2, Vector3, vector};
use nonempty_collections::{IntoNonEmptyIterator as _, NonEmptyIterator as _};
use rasm_optimization::conic::{Block, Refusal, Update, solve};
use rasm_optimization::{Input, OptimizeError};
use rstest::rstest;

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn solved(quadratic: Option<&CscMatrix<f64>>, linear: &[f64], blocks: &[Block]) -> Result<DefaultSolution<f64>, Failure> {
    let (base, remaining) = solve(DefaultSettings::default(), |_| false, quadratic, linear, blocks, &[])?.into_nonempty_iter().next();
    assert_eq!(remaining.len(), 0, "a solve with no updates has only its base solution");
    Ok(base?)
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn cone_coordinates(cone: SupportedConeT<f64>, dimensions: usize) -> Result<Block, OptimizeError> {
    let mut matrix = CscMatrix::identity(dimensions);
    matrix.negate();
    Block::new(cone, matrix, vec![0.0; dimensions])
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SOLUTIONS]

#[test]
fn exponential_cone_encodes_logarithm() -> Result<(), Failure> {
    let exponential = Block::new(ExponentialConeT(), CscMatrix::from(&[[-1.0], [0.0], [0.0]]), vec![0.0, 1.0, E])?;
    let solution = solved(None, &[-1.0], &[exponential])?;
    assert_abs_diff_eq!(solution.x[0], 1.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.s.as_slice(), [1.0, 1.0, E].as_slice(), epsilon = 1.0e-7);
    let dual = Vector3::from_column_slice(&solution.z);
    let tolerance = DefaultSettings::<f64>::default().tol_feas;
    assert_abs_diff_eq!(dual.x, -1.0, epsilon = tolerance);
    assert_abs_diff_eq!(dual.z, -dual.x * (dual.y / dual.x - 1.0).exp(), epsilon = tolerance);
    assert_abs_diff_eq!(dual.dot(&Vector3::from_column_slice(&solution.s)), 0.0, epsilon = tolerance);
    assert_abs_diff_eq!(solution.obj_val, -1.0, epsilon = 1.0e-7);
    Ok(())
}

#[test]
fn generalized_power_cone_bounds_vector_norm() -> Result<(), Failure> {
    let powers = [0.25_f64, 0.75];
    let direction = vector![3.0, 4.0];
    let power = cone_coordinates(GenPowerConeT(powers.to_vec(), direction.len()), powers.len() + direction.len())?;
    let budget = Block::new(ZeroConeT(1), CscMatrix::from(&[[1.0, 1.0, 0.0, 0.0]]), vec![1.0])?;
    let solution = solved(None, &[0.0, 0.0, -direction[0], -direction[1]], &[power, budget])?;
    let peak = powers.into_iter().map(|exponent| exponent.powf(exponent)).product::<f64>();
    let (weighted, bounded) = solution.x.split_at(powers.len());
    assert_abs_diff_eq!(weighted, powers.as_slice(), epsilon = 1.0e-4);
    assert_abs_diff_eq!(bounded, (direction.normalize() * peak).as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(weighted.iter().sum::<f64>(), 1.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.obj_val, -direction.norm() * peak, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn power_cone_maximizes_weighted_geometric_mean() -> Result<(), Failure> {
    let alpha = 0.75_f64;
    let power = cone_coordinates(PowerConeT(alpha), 3)?;
    let budget = Block::new(ZeroConeT(1), CscMatrix::from(&[[1.0, 1.0, 0.0]]), vec![1.0])?;
    let solution = solved(None, &[0.0, 0.0, -1.0], &[power, budget])?;
    let peak = alpha.powf(alpha) * (1.0 - alpha).powf(1.0 - alpha);
    assert_abs_diff_eq!(solution.x[0], alpha, epsilon = 1.0e-4);
    assert_abs_diff_eq!(solution.x[1], 1.0 - alpha, epsilon = 1.0e-4);
    assert_abs_diff_eq!(solution.x[2], peak, epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.x[0] + solution.x[1], 1.0, epsilon = 1.0e-7);
    assert_abs_diff_eq!(solution.obj_val, -peak, epsilon = 1.0e-7);
    Ok(())
}

#[rstest]
#[case::symmetric(CscMatrix::from(&[[4.0, 1.0], [1.0, 2.0]]))]
#[case::upper_triangle(CscMatrix::from(&[[4.0, 1.0], [0.0, 2.0]]))]
fn quadratic_program_satisfies_kkt(#[case] stored_quadratic: CscMatrix<f64>) -> Result<(), Failure> {
    let equality = [1.0, 1.0];
    let bounds = [[-1.0, 0.0], [0.0, -1.0]];
    let rhs = vector![1.0, 0.0, 0.0];
    let blocks = [Block::new(ZeroConeT(1), CscMatrix::from(&[equality]), vec![rhs[0]])?, Block::new(NonnegativeConeT(2), CscMatrix::from(&bounds), rhs.as_slice()[1..].to_vec())?];
    let quadratic = Matrix2::new(4.0, 1.0, 1.0, 2.0);
    let linear = Vector2::new(-6.0, -2.0);

    let solution = solved(Some(&stored_quadratic), linear.as_slice(), &blocks)?;
    let matrix = Matrix3x2::from_row_iterator(iter::once(equality).chain(bounds).flatten());
    let x = Vector2::from_column_slice(&solution.x);
    let slacks = Vector3::from_column_slice(&solution.s);
    let duals = Vector3::from_column_slice(&solution.z);

    let feasibility = DefaultSettings::<f64>::default().tol_feas * linear.amax();
    let gap = DefaultSettings::<f64>::default().tol_gap_rel;
    assert_abs_diff_eq!(x.as_slice(), [1.0, 0.0].as_slice(), epsilon = feasibility);
    assert_abs_diff_eq!(slacks.as_slice(), [0.0, 1.0, 0.0].as_slice(), epsilon = feasibility);
    assert_abs_diff_eq!(duals.as_slice(), [2.0, 0.0, 1.0].as_slice(), epsilon = feasibility);
    assert_abs_diff_eq!((matrix * x + slacks).as_slice(), rhs.as_slice(), epsilon = feasibility);
    assert_abs_diff_eq!((quadratic * x + linear + matrix.transpose() * duals).as_slice(), [0.0, 0.0].as_slice(), epsilon = feasibility);
    assert_abs_diff_eq!(slacks.dot(&duals), 0.0, epsilon = feasibility);
    assert_relative_eq!(solution.obj_val, x.dot(&(quadratic * x * 0.5 + linear)), max_relative = gap);
    assert_relative_eq!(solution.obj_val, -4.0, max_relative = gap);
    assert_relative_eq!(solution.obj_val_dual, solution.obj_val, max_relative = gap);
    Ok(())
}

#[test]
fn second_order_cone_projects_onto_sphere() -> Result<(), Failure> {
    let ball = Block::new(SecondOrderConeT(3), CscMatrix::from(&[[0.0, 0.0], [-1.0, 0.0], [0.0, -1.0]]), vec![1.0, 0.0, 0.0])?;
    let quadratic = CscMatrix::from(&[[2.0, 0.0], [0.0, 2.0]]);
    let point = Vector2::new(3.0, 4.0);
    let solution = solved(Some(&quadratic), (point * -2.0).as_slice(), &[ball])?;
    let projected = point.normalize();
    let multiplier = 2.0 * (point.norm() - 1.0);
    let tolerance = DefaultSettings::<f64>::default().tol_ktratio;
    assert_abs_diff_eq!(solution.x.as_slice(), projected.as_slice(), epsilon = tolerance);
    assert_abs_diff_eq!(solution.s.as_slice(), [1.0, projected.x, projected.y].as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(solution.z.as_slice(), [multiplier, -multiplier * projected.x, -multiplier * projected.y].as_slice(), epsilon = tolerance * multiplier);
    assert_relative_eq!(solution.obj_val, (-2.0_f64).mul_add(point.norm(), 1.0), max_relative = 1.0e-7);
    Ok(())
}

#[test]
fn semidefinite_epigraph_finds_largest_eigenvalue() -> Result<(), Failure> {
    let matrix = Matrix2::new(2.0, 1.0, 1.0, 4.0);
    let psd = Block::new(PSDTriangleConeT(2), CscMatrix::from(&[[-1.0], [0.0], [-1.0]]), vec![-matrix[(0, 0)], -SQRT_2 * matrix[(0, 1)], -matrix[(1, 1)]])?;
    let solution = solved(None, &[1.0], &[psd])?;
    let eigen = matrix.symmetric_eigen();
    let (axis, eigenvalue) = eigen.eigenvalues.argmax();
    let direction = eigen.eigenvectors.column(axis);
    let projector = direction * direction.transpose();
    let slack = Matrix2::identity() * eigenvalue - matrix;
    assert_abs_diff_eq!(solution.x[0], eigenvalue, epsilon = 1.0e-6);
    assert_abs_diff_eq!(solution.s.as_slice(), [slack[(0, 0)], SQRT_2 * slack[(0, 1)], slack[(1, 1)]].as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(solution.z.as_slice(), [projector[(0, 0)], SQRT_2 * projector[(0, 1)], projector[(1, 1)]].as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(solution.obj_val, eigenvalue, epsilon = 1.0e-6);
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
    assert_abs_diff_eq!(solution.z.as_slice(), [0.0, 2.0].as_slice(), epsilon = 1.0e-7);
    Ok(())
}

// --- [CERTIFICATES]

#[test]
fn infeasible_constraints_return_farkas_certificate() -> Result<(), Failure> {
    let constraints = Block::new(NonnegativeConeT(2), CscMatrix::from(&[[1.0], [-1.0]]), vec![0.0, -1.0])?;
    let outcome = solve(DefaultSettings::default(), |_| false, None, &[0.0], &[constraints], &[])?;
    assert_matches!(outcome.first(), Err(errors) if matches!(errors.first(), OptimizeError::Conic { solution }
        if solution.status == SolverStatus::PrimalInfeasible
            && solution.obj_val.is_nan() && solution.obj_val_dual.is_nan()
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
            && solution.obj_val.is_nan() && solution.obj_val_dual.is_nan()
            && solution.x[0] > 0.0 && solution.s[0] >= 0.0
            && (solution.s[0] - solution.x[0]).abs() <= 1e-7));
    Ok(())
}

// --- [UPDATES]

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
    let replacement = CscMatrix::from(&[[4.0]]);
    let block = |coefficient, upper| Block::new(NonnegativeConeT(1), CscMatrix::from(&[[coefficient]]), vec![upper]);
    let base_blocks = [block(1.0, 3.0)?];
    let updates = [Update { quadratic: Some(replacement.clone()), linear: vec![-6.0], blocks: vec![block(2.0, 2.0)?] }, Update { linear: vec![-2.0], .. }, Update { .. }];
    let warm = solve(DefaultSettings::default(), |_| false, Some(&base), &[-4.0], &base_blocks, &updates)?;
    let cold = [(&base, -4.0, 1.0, 3.0, 2.0), (&replacement, -6.0, 2.0, 2.0, 1.0), (&replacement, -2.0, 2.0, 2.0, 0.5), (&replacement, -2.0, 2.0, 2.0, 0.5)];
    let settings = DefaultSettings { verbose: false, presolve_enable: false, input_sparse_dropzeros: false, chordal_decomposition_enable: false, ..DefaultSettings::default() };
    assert_eq!(warm.len().get(), cold.len());
    iter::zip(warm, cold).try_for_each(|(outcome, (quadratic, linear, coefficient, upper, expected))| {
        let result = outcome?;
        let mut native = DefaultSolver::new(quadratic, &[linear], &CscMatrix::from(&[[coefficient]]), &[upper], &[NonnegativeConeT(1)], settings.clone()).map_err(OptimizeError::from)?;
        native.solve();
        let baseline = native.solution;
        let tolerance = settings.tol_feas * upper;
        assert_eq!(result.status, baseline.status);
        assert_abs_diff_eq!(result.x.as_slice(), [expected].as_slice(), epsilon = tolerance);
        assert_abs_diff_eq!(result.s.as_slice(), baseline.s.as_slice(), epsilon = tolerance);
        assert_abs_diff_eq!(result.z.as_slice(), baseline.z.as_slice(), epsilon = tolerance);
        assert_relative_eq!(result.obj_val, baseline.obj_val, max_relative = settings.tol_gap_rel);
        assert_relative_eq!(result.obj_val_dual, baseline.obj_val_dual, max_relative = settings.tol_gap_rel);
        Ok(())
    })
}

// --- [INVALID_INPUTS]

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
#[case::nan(NonnegativeConeT(1), f64::NAN)]
#[case::negative_infinity(NonnegativeConeT(1), f64::NEG_INFINITY)]
#[case::zero_cone_infinity(ZeroConeT(1), f64::INFINITY)]
fn block_rejects_illegal_constant(#[case] cone: SupportedConeT<f64>, #[case] constant: f64) {
    assert_matches!(Block::new(cone, CscMatrix::zeros((1, 1)), vec![constant]), Err(OptimizeError::Cone { reason: Refusal::Constant { index: 0 }, .. }));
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

#[test]
fn mixed_triangle_requires_every_mirror() {
    let quadratic = CscMatrix::from(&[[4.0, 1.0, 0.0], [0.0, 4.0, 1.0], [0.0, 1.0, 4.0]]);
    let outcome = solve(DefaultSettings::default(), |_| false, Some(&quadratic), &[1.0, 1.0, 1.0], &[], &[]);
    assert_matches!(outcome, Err(errors) if errors.iter().any(|err| matches!(err, OptimizeError::Quadratic { row: 0, column: 1 })));
}

#[test]
fn solve_rejects_matrix_incompatible_with_variables() -> Result<(), Failure> {
    let constraint = Block::new(ZeroConeT(1), CscMatrix::zeros((1, 1)), vec![0.0])?;
    let outcome = solve(DefaultSettings::default(), |_| false, None, &[0.0, 0.0], &[constraint], &[]);
    assert_matches!(outcome, Err(errors) if matches!(errors.first(), OptimizeError::Shape { input: Input::Block { block: 0 }, expected: 2, found: 1 }));
    Ok(())
}
