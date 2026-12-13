use core::cmp::Ordering;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use nalgebra::DMatrix;
use proptest::prelude::{Just, Strategy, prop_assert, prop_assert_eq, prop_oneof};
use proptest::property_test;
use rasm_optimization::{Input, OptimizeError, Rank, rank};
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
        Ordering::Equal => {
            let directions = (0..objectives.nrows()).map(|row| objective_order(objectives[(row, left)], objectives[(row, right)]));
            directions.clone().all(Ordering::is_le) && directions.into_iter().any(Ordering::is_lt)
        }
    };
    let predecessors = Vec::from_fn(points, |point| (0..points).filter(|&other| dominates(other, point)).collect::<Vec<_>>());
    let fronts = (0..points).sorted_by_key(|&point| predecessors[point].len()).fold(vec![0; points], |fronts, point| {
        let front = predecessors[point].iter().map(|&other| fronts[other] + 1).max().unwrap_or_default();
        Vec::from_fn(points, |slot| if slot == point { front } else { fronts[slot] })
    });
    let crowding = (0..=fronts.iter().copied().max().unwrap_or_default())
        .flat_map(|front| {
            let members = (0..points).filter(|&point| fronts[point] == front).collect::<Vec<_>>();
            (0..objectives.nrows()).flat_map(move |row| {
                let sorted = members
                    .iter()
                    .copied()
                    .filter(|&point| !objectives[(row, point)].is_nan())
                    .sorted_by(|&left, &right| objective_order(objectives[(row, left)], objectives[(row, right)]).then_with(|| tie_break(left, right)).then(left.cmp(&right)))
                    .collect::<Vec<_>>();
                let scale = sorted.iter().map(|&point| objectives[(row, point)].abs()).filter(|magnitude| magnitude.is_finite()).fold(f64::MIN_POSITIVE, f64::max);
                let normalized = sorted.iter().map(|&point| objectives[(row, point)] / scale).collect::<Vec<_>>();
                let finite = normalized.iter().copied().filter(|value| value.is_finite());
                let span = finite.clone().fold(f64::NEG_INFINITY, f64::max) - finite.fold(f64::INFINITY, f64::min);
                sorted
                    .iter()
                    .enumerate()
                    .map(|(slot, &point)| {
                        let share = match slot {
                            0 => f64::INFINITY,
                            last if last == sorted.len() - 1 => f64::INFINITY,
                            interior if span > 0.0 => (normalized[interior + 1] - normalized[interior - 1]) / span,
                            _ => 0.0,
                        };
                        (point, share)
                    })
                    .collect::<Vec<_>>()
            })
        })
        .into_grouping_map()
        .fold(0.0, |total, _, share| total + share);
    Vec::from_fn(points, |point| Rank { point, front: fronts[point], violation: violations[point], crowding: crowding.get(&point).copied().unwrap_or_default() })
}

fn population() -> impl Strategy<Value = (DMatrix<f64>, DMatrix<f64>)> {
    (1..=5_usize, 0..=40_usize, 0..=3_usize)
        .prop_flat_map(|(dimensions, points, violations)| {
            let objective = prop_oneof![8 => (-4_i16..=4).prop_map(f64::from), 1 => Just(-1e308), 1 => Just(1e308), 1 => Just(f64::NAN)];
            (Just((dimensions, points, violations)), proptest::collection::vec(objective, dimensions * points), proptest::collection::vec((-2_i16..=2).prop_map(f64::from), violations * points))
        })
        .prop_map(|((dimensions, points, violations), objectives, constraints)| (DMatrix::from_vec(dimensions, points, objectives), DMatrix::from_vec(violations, points, constraints)))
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

#[test]
fn constraints_are_aligned_by_population_column() {
    let objectives = DMatrix::from_element(2, 3, 1.0);
    let constraints = DMatrix::from_element(1, 2, 0.0);
    assert_matches!(rank(objectives.as_view(), Some(constraints.as_view())), Err(OptimizeError::Shape { input: Input::Constraints, expected: 3, found: 2 }));
}
