use core::assert_matches;
use core::num::NonZero;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use nalgebra::DMatrix;
use nonempty_collections::{NEBTreeMap, nebtm};
use proptest::property_test;
use rand::SeedableRng as _;
use rand::rngs::StdRng;
use rasm_stats::{Bounds, BoundsError, Design, StatsError, Window, WindowError, sample};
use rstest::rstest;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::equal(2.0, 2.0)]
#[case::reversed(3.0, 2.0)]
#[case::nan_start(f64::NAN, 2.0)]
#[case::infinite_end(0.0, f64::INFINITY)]
#[case::span_overflow(-f64::MAX, f64::MAX)]
fn bounds_require_a_positive_finite_span(#[case] start: f64, #[case] last: f64) {
    assert_matches!(Bounds::try_new(RangeInclusive { start, last }), Err(BoundsError::PredicateViolated), "bounds [{start}, {last}]");
}

#[test]
fn reversed_sobol_window_is_refused() {
    assert_matches!(Window::try_new(RangeInclusive { start: 12, last: 11 }), Err(WindowError::PredicateViolated));
}

#[rstest]
#[case::single_level(NonZero::<u16>::MIN, &[-1.0, 13.0])]
#[case::three_levels(const { NonZero::new(3).unwrap() }, &[-4.0, 10.0, -4.0, 13.0, -4.0, 16.0, -1.0, 10.0, -1.0, 13.0, -1.0, 16.0, 2.0, 10.0, 2.0, 13.0, 2.0, 16.0])]
fn factorial_spans_the_entire_cartesian_grid(#[case] levels: NonZero<u16>, #[case] expected: &[f64]) -> Result<(), Failure> {
    let space = nebtm!["length" => Bounds::try_new(RangeInclusive { start: -4.0, last: 2.0 })?, "width" => Bounds::try_new(RangeInclusive { start: 10.0, last: 16.0 })?];
    let points = sample(&space, Design::Factorial { levels }, &mut StdRng::seed_from_u64(42))?;
    let mut actual = points.column_iter().map(|column| [column[0], column[1]]).collect::<Vec<_>>();
    actual.sort_by(|left, right| left[0].total_cmp(&right[0]).then_with(|| left[1].total_cmp(&right[1])));
    assert_eq!(points.nrows(), 2);
    let actual = DMatrix::from_iterator(2, actual.len(), actual.into_iter().flatten());
    let expected = DMatrix::from_column_slice(2, expected.len() / 2, expected);
    assert_eq!(actual.shape(), expected.shape());
    assert_abs_diff_eq!((actual - expected).norm(), 0.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn factorial_overflow_is_refused_before_allocation() -> Result<(), Failure> {
    let bounds = Bounds::try_new(RangeInclusive { start: 0.0, last: 1.0 })?;
    let space = NEBTreeMap::try_from_map((0..usize::BITS).map(|index| (index, bounds)).collect()).ok_or(Failure::Missing(Missing::NonemptySpace))?;
    let levels = const { NonZero::new(2).unwrap() };
    assert_matches!(sample(&space, Design::Factorial { levels }, &mut StdRng::seed_from_u64(42)), Err(StatsError::Factorial { levels: actual, dimensions }) if actual == levels && dimensions.get() == usize::BITS as usize);
    Ok(())
}

#[property_test]
fn latin_hypercube_covers_each_stratum_exactly_once(#[strategy = 1_usize..128] count: usize, seed: u64) {
    let space = nebtm!["length" => Bounds::try_new(RangeInclusive { start: -4.0, last: 2.0 })?, "width" => Bounds::try_new(RangeInclusive { start: 10.0, last: 16.0 })?];
    let points = sample(&space, Design::LatinHypercube { points: NonZero::new(count).ok_or_else(|| proptest::test_runner::TestCaseError::fail("positive count"))? }, &mut StdRng::seed_from_u64(seed))?;
    proptest::prop_assert_eq!(points.shape(), (2, count));
    for (index, lower) in [-4.0, 10.0].into_iter().enumerate() {
        let mut coordinates = points.row(index).iter().copied().collect::<Vec<_>>();
        coordinates.sort_by(f64::total_cmp);
        let strata = nalgebra::convert::<usize, f64>(count);
        for (stratum, coordinate) in coordinates.into_iter().enumerate() {
            let beginning = nalgebra::convert::<usize, f64>(stratum) * 6.0 / strata + lower;
            let end = nalgebra::convert::<usize, f64>(stratum + 1) * 6.0 / strata + lower;
            proptest::prop_assert!((beginning..end).contains(&coordinate), "dimension {index}, stratum {stratum}, coordinate {coordinate} outside [{beginning},{end})");
        }
    }
}

#[test]
fn sobol_inclusive_window_is_a_repeatable_subsequence_independent_of_rng() -> Result<(), Failure> {
    let space = nebtm!["length" => Bounds::try_new(RangeInclusive { start: -4.0, last: 2.0 })?, "width" => Bounds::try_new(RangeInclusive { start: 10.0, last: 16.0 })?];
    let draw = |start, last, seed, rng_seed| -> Result<_, Failure> {
        Ok(sample(&space, Design::Sobol { window: Window::try_new(RangeInclusive { start, last })?, seed }, &mut StdRng::seed_from_u64(rng_seed))?)
    };
    let all = draw(7, 21, 93, 4)?;
    let middle = draw(13, 17, 93, 8)?;
    let singleton = draw(21, 21, 93, 9)?;
    assert_eq!(middle.shape(), (2, 5));
    assert_eq!(middle, all.columns(6, 5).into_owned());
    assert_eq!(singleton, all.columns(14, 1).into_owned());
    assert!((middle - draw(13, 17, 94, 8)?).norm() > 1.0e-6, "scramble seed changes the design");
    Ok(())
}

#[test]
fn random_design_respects_bounds_and_honors_rng_seed() -> Result<(), Failure> {
    let space = nebtm!["length" => Bounds::try_new(RangeInclusive { start: -4.0, last: 2.0 })?, "width" => Bounds::try_new(RangeInclusive { start: 10.0, last: 16.0 })?];
    let design = Design::Random { points: const { NonZero::new(256).unwrap() } };
    let draws = sample(&space, design, &mut StdRng::seed_from_u64(12))?;
    let repeated = sample(&space, design, &mut StdRng::seed_from_u64(12))?;
    let alternative = sample(&space, design, &mut StdRng::seed_from_u64(13))?;
    assert_eq!(draws.shape(), (2, 256));
    assert_eq!(draws, repeated);
    assert!((&draws - alternative).norm() > 1.0, "rng seed changes draws");
    assert!(draws.row(0).iter().all(|coordinate| (-4.0..2.0).contains(coordinate)), "length draws respect bounds");
    assert!(draws.row(1).iter().all(|coordinate| (10.0..16.0).contains(coordinate)), "width draws respect bounds");
    assert_abs_diff_eq!(draws.row(0).mean(), -1.0, epsilon = 0.5);
    assert_abs_diff_eq!(draws.row(1).mean(), 13.0, epsilon = 0.5);
    Ok(())
}
