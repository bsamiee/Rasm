use core::cmp::Ordering;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use nalgebra::DMatrix;
use proptest::prelude::{Just, Strategy, prop_assert, prop_assert_eq, prop_oneof};
use proptest::property_test;
use rasm_optimization::pareto::{Rank, rank};
use rasm_optimization::{Input, OptimizeError};
use rstest::rstest;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn reference(objectives: &DMatrix<f64>, constraints: &DMatrix<f64>) -> Vec<Rank> {
    let objective_order = |left: f64, right: f64| match (left.is_nan(), right.is_nan()) {
        (true, false) => Ordering::Greater,
        (false, true) => Ordering::Less,
        (true, true) => Ordering::Equal,
        (false, false) => left.total_cmp(&right),
    };
    let tie_break = |left: usize, right: usize| {
        (0..objectives.nrows()).map(|axis| objective_order(objectives[(axis, left)], objectives[(axis, right)])).find(|direction| !direction.is_eq()).unwrap_or(Ordering::Equal)
    };

    let points = objectives.ncols();
    let violations = constraints.column_iter().map(|column| column.iter().copied().filter(|&value| value > 0.0).sum::<f64>()).collect::<Vec<_>>();
    let dominates = |left: usize, right: usize| match violations[left].total_cmp(&violations[right]) {
        Ordering::Less => true,
        Ordering::Greater => false,
        Ordering::Equal if violations[left] > 0.0 => false,
        Ordering::Equal => (0..objectives.nrows())
            .map(|row| objective_order(objectives[(row, left)], objectives[(row, right)]))
            .try_fold(false, |improves, direction| direction.is_le().then_some(improves || direction.is_lt()))
            .unwrap_or_default(),
    };
    let predecessors = Vec::from_fn(points, |point| (0..points).filter(|&other| dominates(other, point)).collect::<Vec<_>>());
    let mut fronts = vec![0; points];
    (0..points).sorted_by_key(|&point| predecessors[point].len()).for_each(|point| {
        fronts[point] = predecessors[point].iter().map(|&other| fronts[other] + 1).max().unwrap_or_default();
    });

    let mut crowding = vec![0.0; points];
    let mut sorted = Vec::with_capacity(points);
    let accumulate = |row: usize, group: &[usize], distances: &mut [f64]| {
        let value = |point: usize| objectives[(row, point)];
        let scale = group.iter().map(|&point| value(point).abs()).filter(|magnitude| magnitude.is_finite()).fold(f64::MIN_POSITIVE, f64::max);
        let normalized = |point| value(point) / scale;
        let finite = group.iter().copied().map(normalized).filter(|entry| entry.is_finite());
        let span = finite.clone().fold(f64::NEG_INFINITY, f64::max) - finite.fold(f64::INFINITY, f64::min);
        group.iter().enumerate().for_each(|(index, &point)| {
            distances[point] += match index {
                boundary if boundary == 0 || boundary == group.len() - 1 => f64::INFINITY,
                middle if span > 0.0 => (normalized(group[middle + 1]) - normalized(group[middle - 1])) / span,
                _ => 0.0,
            };
        });
    };
    (0..objectives.nrows()).for_each(|row| {
        let value = |point: usize| objectives[(row, point)];
        sorted.clear();
        sorted.extend((0..points).filter(|&point| !value(point).is_nan()));
        sorted.sort_unstable_by(|&left, &right| fronts[left].cmp(&fronts[right]).then_with(|| objective_order(value(left), value(right))).then_with(|| tie_break(left, right)).then(left.cmp(&right)));
        sorted.chunk_by(|&left, &right| fronts[left] == fronts[right]).for_each(|group| accumulate(row, group, &mut crowding));
    });

    Vec::from_fn(points, |point| Rank { point, front: fronts[point], violation: violations[point], crowding: crowding[point] })
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn population() -> impl Strategy<Value = (DMatrix<f64>, DMatrix<f64>)> {
    (1..=5_usize, 0..=40_usize, 0..=3_usize)
        .prop_flat_map(|(dimensions, points, violations)| {
            let objective = prop_oneof![8 => (-4_i16..=4).prop_map(f64::from), 1 => Just(-1e308), 1 => Just(1e308), 1 => Just(f64::NAN)];
            (Just((dimensions, points, violations)), proptest::collection::vec(objective, dimensions * points), proptest::collection::vec((-2_i16..=2).prop_map(f64::from), violations * points))
        })
        .prop_map(|((dimensions, points, violations), objectives, constraints)| (DMatrix::from_vec(dimensions, points, objectives), DMatrix::from_vec(violations, points, constraints)))
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::both_feasible([0.0, 0.0], [0, 1])]
#[case::inferior_objective_feasible([0.1, 0.0], [1, 0])]
#[case::equally_infeasible([1.0, 1.0], [0, 0])]
#[case::lower_violation_dominates([2.0, 1.0], [1, 0])]
fn deb_constraint_dominance_precedes_objective(#[case] violations: [f64; 2], #[case] fronts: [usize; 2]) -> Result<(), OptimizeError> {
    let objectives = DMatrix::from_row_slice(1, 2, &[0.0, 9.0]);
    let constraints = DMatrix::from_row_slice(1, 2, &violations);
    let mut found = rank(objectives.as_view(), Some(constraints.as_view()))?;
    found.sort_by_key(|member| member.point);
    assert_eq!(found.iter().map(|member| member.front).collect::<Vec<_>>(), fronts);
    assert_abs_diff_eq!(found[0].violation, violations[0], epsilon = 1.0e-12);
    assert_abs_diff_eq!(found[1].violation, violations[1], epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn identical_objectives_share_front_and_nan_is_worst() -> Result<(), OptimizeError> {
    let objectives = DMatrix::from_row_slice(1, 4, &[2.0, f64::NAN, 2.0, 2.0]);
    let mut found = rank(objectives.as_view(), None)?;
    found.sort_by_key(|member| member.point);
    assert_eq!(found.iter().map(|member| member.front).collect::<Vec<_>>(), vec![0, 1, 0, 0]);
    assert_eq!(found[0].crowding, f64::INFINITY);
    assert_abs_diff_eq!(found[1].crowding, 0.0);
    assert_abs_diff_eq!(found[2].crowding, 0.0);
    assert_eq!(found[3].crowding, f64::INFINITY);
    Ok(())
}

#[property_test]
fn ranking_matches_pairwise_domination_dag(#[strategy = population()] population: (DMatrix<f64>, DMatrix<f64>)) {
    let (objectives, constraints) = population;
    let expected = reference(&objectives, &constraints);
    let mut found = rank(objectives.as_view(), Some(constraints.as_view()))?;
    prop_assert!(
        found.array_windows().all(|[before, after]| before.front < after.front || (before.front == after.front && before.crowding >= after.crowding)),
        "ranks must appear by front, then decreasing crowding: {found:?}"
    );
    found.sort_by_key(|member| member.point);
    prop_assert_eq!(found.len(), expected.len());
    iter::zip(&found, expected).try_for_each(|(got, want)| {
        prop_assert_eq!((got.point, got.front, got.violation), (want.point, want.front, want.violation));
        prop_assert!(
            got.crowding.total_cmp(&want.crowding).is_eq() || (got.crowding - want.crowding).abs() <= 1.0e-10,
            "crowding for point {}: got {}, expected {}",
            got.point,
            got.crowding,
            want.crowding
        );
        Ok(())
    })?;
}

#[test]
fn extreme_tradeoff_spans_do_not_overflow_crowding() -> Result<(), OptimizeError> {
    let objectives = DMatrix::from_row_slice(2, 3, &[-1.0e308, 0.0, 1.0e308, 1.0e308, 0.0, -1.0e308]);
    let mut found = rank(objectives.as_view(), None)?;
    found.sort_by_key(|member| member.point);
    assert_eq!(found.iter().map(|member| member.front).collect::<Vec<_>>(), vec![0, 0, 0]);
    assert_eq!(found[0].crowding, f64::INFINITY);
    assert_abs_diff_eq!(found[1].crowding, 2.0, epsilon = 1.0e-12);
    assert_eq!(found[2].crowding, f64::INFINITY);
    Ok(())
}

#[test]
fn constraints_are_aligned_by_population_column() {
    let objectives = DMatrix::from_element(2, 3, 1.0);
    let constraints = DMatrix::from_element(1, 2, 0.0);
    assert_matches!(rank(objectives.as_view(), Some(constraints.as_view())), Err(OptimizeError::Shape { input: Input::Constraints, expected: 3, found: 2 }));
}
