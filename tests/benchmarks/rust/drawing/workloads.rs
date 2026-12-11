use core::fmt::{self, Display};
use core::hint::black_box;

use itertools::Itertools as _;
use kurbo::Point;
use nonempty_collections::NEVec;
use rasm_bench::{assert_digest, digest_chunks, must};
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Measurement {
    Timing,
    Native,
}

// --- [MODELS] --------------------------------------------------------------------------

pub(crate) struct Case {
    pub(crate) name: String,
    pub(crate) measurement: Measurement,
    pub(crate) prepare: Box<dyn Fn() -> Prepared>,
}

impl Case {
    fn new(name: String, measurement: Measurement, prepare: impl Fn() -> Prepared + 'static) -> Self { Self { name, measurement, prepare: Box::new(prepare) } }
}

pub(crate) struct Prepared {
    pub(crate) digest: u64,
    pub(crate) run: Box<dyn FnMut()>,
}

impl Prepared {
    fn new<F, O>(mut run: F, verify: impl FnOnce(&O) -> u64) -> Self
    where F: FnMut() -> O + 'static {
        let digest = verify(&run());
        Self { digest, run: Box::new(move || drop(black_box(run()))) }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

struct Failure<E>(NEVec<E>);

impl<E: Display> Display for Failure<E> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "{}", self.0.iter().format("\n")) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases(measurement: Measurement) -> impl Iterator<Item = Case> {
    views::cases().chain(linework::cases()).chain(drafting::cases()).filter(move |case| measurement == Measurement::Timing || case.measurement == Measurement::Native)
}

fn value<T, E>(result: Result<T, NEVec<E>>) -> T
where E: Display {
    must(result.map_err(Failure))
}

fn tolerance() -> StrictlyPositiveFinite { must(StrictlyPositiveFinite::new(0.001)) }

fn coordinate(value: f64) -> u64 {
    let grid = (value * 16.0).round() + 0.0;
    assert!((value - grid / 16.0).abs() <= 2.0 * tolerance().get(), "fixture coordinate {value} is outside the geometry snapping tolerance");
    grid.to_bits()
}

fn segment_key([start, end]: [Point; 2]) -> [u64; 4] {
    let mut ends = [start, end].map(|point| [coordinate(point.x), coordinate(point.y)]);
    ends.sort_unstable();
    let [[x0, y0], [x1, y1]] = ends;
    [x0, y0, x1, y1]
}

fn checked_keys<const WIDTH: usize>(expected: impl IntoIterator<Item = [u64; WIDTH]>, actual: impl IntoIterator<Item = [u64; WIDTH]>) -> u64 {
    let digest = |keys: Vec<[u64; WIDTH]>| {
        let mut sorted = keys;
        sorted.sort_unstable();
        digest_chunks(sorted.into_iter().flatten().map(u64::to_le_bytes))
    };
    let expected = digest(expected.into_iter().collect());
    let actual = digest(actual.into_iter().collect());
    must(assert_digest(expected, actual));
    actual
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod drafting;
mod linework;
mod views;
