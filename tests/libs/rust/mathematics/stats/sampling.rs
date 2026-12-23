use core::num::NonZero;
use core::range::RangeInclusive;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use nonempty_collections::{NEBTreeMap, nebtm};
use proptest::property_test;
use rand::SeedableRng as _;
use rand::rngs::StdRng;
use rasm_stats::sampling::{Design, Window, WindowError, sample};
use rasm_stats::{Bounds, BoundsError, StatsError};
use rstest::rstest;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

fn space() -> Result<NEBTreeMap<&'static str, Bounds>, BoundsError> {
    Ok(nebtm!["length" => Bounds::try_new(RangeInclusive { start: -4.0, last: 2.0 })?, "width" => Bounds::try_new(RangeInclusive { start: 10.0, last: 16.0 })?])
}

// --- [TESTS] ---------------------------------------------------------------------------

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
fn factorial_overflow_is_refused_before_allocation() -> Result<(), Failure> {
    let bounds = Bounds::try_new(RangeInclusive { start: 0.0, last: 1.0 })?;
    let space = NEBTreeMap::try_from_map((0..usize::BITS).map(|index| (index, bounds)).collect()).ok_or(core::panic::Location::caller())?;
    let levels = const { NonZero::new(2).unwrap() };
    let result = sample(&space, Design::Factorial { levels }, &mut StdRng::seed_from_u64(42));
    assert_matches!(result, Err(StatsError::Factorial { levels: actual, dimensions }) if actual == levels && dimensions.get() == usize::BITS.strict_cast::<usize>());
    Ok(())
}

#[rstest]
#[case::single_level(NonZero::<u16>::MIN, &[[-1.0, 13.0]])]
#[case::three_levels(const { NonZero::new(3).unwrap() }, &[[-4.0, 10.0], [-4.0, 13.0], [-4.0, 16.0], [-1.0, 10.0], [-1.0, 13.0], [-1.0, 16.0], [2.0, 10.0], [2.0, 13.0], [2.0, 16.0]])]
fn factorial_spans_the_entire_cartesian_grid(#[case] levels: NonZero<u16>, #[case] expected: &[[f64; 2]]) -> Result<(), Failure> {
    let mut points = sample(&space()?, Design::Factorial { levels }, &mut StdRng::seed_from_u64(42))?;
    assert_eq!(points.shape(), (2, expected.len()));
    points.as_mut_slice().as_chunks_mut::<2>().0.sort_unstable_by(|left, right| left[0].total_cmp(&right[0]).then_with(|| left[1].total_cmp(&right[1])));
    let squared_error = iter::zip(points.as_slice(), expected.as_flattened()).map(|(actual, expected)| (actual - expected).powi(2)).sum::<f64>();
    assert_abs_diff_eq!(squared_error.sqrt(), 0.0, epsilon = 1.0e-12);
    Ok(())
}

#[property_test]
fn latin_hypercube_covers_each_stratum_exactly_once(#[strategy = (0_usize..127).prop_map(|offset| NonZero::<usize>::MIN.saturating_add(offset))] count: NonZero<usize>, seed: u64) {
    let space = space()?;
    let points = sample(&space, Design::LatinHypercube { points: count }, &mut StdRng::seed_from_u64(seed))?;
    proptest::prop_assert_eq!(points.shape(), (space.len().get(), count.get()));
    iter::zip(space.iter(), points.row_iter()).try_for_each(|((name, bounds), row)| {
        let edge = |stratum: usize| stratum as f64 * (bounds.last - bounds.start) / count.get() as f64 + bounds.start;
        row.iter().copied().sorted_by(f64::total_cmp).enumerate().try_for_each(|(stratum, coordinate)| {
            let range = edge(stratum)..edge(stratum + 1);
            proptest::prop_assert!(range.contains(&coordinate), "{name}, stratum {stratum}, coordinate {coordinate} outside {range:?}");
            Ok(())
        })
    })?;
}

#[test]
fn random_design_respects_bounds_and_honors_rng_seed() -> Result<(), Failure> {
    let space = space()?;
    let points = const { NonZero::new(256).unwrap() };
    let draw = |seed| sample(&space, Design::Random { points }, &mut StdRng::seed_from_u64(seed));
    let draws = draw(12)?;
    assert_eq!(draws.shape(), (space.len().get(), points.get()));
    assert_eq!(draws, draw(12)?);
    assert!((&draws - draw(13)?).norm() > 1.0, "rng seed changes draws");
    iter::zip(space.iter(), draws.row_iter()).for_each(|((name, bounds), row)| {
        let range = bounds.start..bounds.last;
        assert!(row.iter().all(|coordinate| range.contains(coordinate)), "{name} draws respect {range:?}");
        assert_abs_diff_eq!(row.mean(), bounds.start.midpoint(bounds.last), epsilon = 0.5);
    });
    Ok(())
}

#[test]
fn reversed_sobol_window_is_refused() {
    assert_matches!(Window::try_new(RangeInclusive { start: 12, last: 11 }), Err(WindowError::PredicateViolated));
}

#[test]
fn sobol_inclusive_window_is_a_repeatable_subsequence_independent_of_rng() -> Result<(), Failure> {
    let space = space()?;
    let draw = |start, last, seed, rng_seed| -> Result<_, Failure> {
        sample(&space, Design::Sobol { window: Window::try_new(RangeInclusive { start, last })?, seed }, &mut StdRng::seed_from_u64(rng_seed)).map_err(Failure::from)
    };
    let all = draw(7, 21, 93, 4)?;
    let middle = draw(13, 17, 93, 8)?;
    let singleton = draw(21, 21, 93, 9)?;
    assert_eq!(middle.shape(), (2, 5));
    assert_eq!(middle, all.columns(6, 5));
    assert_eq!(singleton, all.columns(14, 1));
    assert!((middle - draw(13, 17, 94, 8)?).norm() > 1.0e-6, "scramble seed changes the design");
    Ok(())
}
