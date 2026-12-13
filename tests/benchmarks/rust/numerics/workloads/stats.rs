use core::f64::consts::{PI, TAU};
use core::iter;
use core::num::NonZero;
use core::ops::ControlFlow;
use core::range::RangeInclusive;
use std::sync::LazyLock;

use average::Variance;
use datasketches::tdigest::TDigest;
use itertools::{Itertools as _, iproduct};
use nalgebra::DMatrix;
use nonempty_collections::{NEBTreeMap, NEVec, nebtm};
use nuts_rs::DiagNutsSettings;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_stats::descriptive::{Dependence, dependence, quantile};
use rasm_stats::{Bounds, Interval, Levels, Morris, OpenUnitInterval, Saltelli, Summary, Window, bootstrap, calibrate, convergence};
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use strum::{IntoStaticStr, VariantArray};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Collection {
    Sequential,
    Parallel,
}

impl Collection {
    fn stream(self, samples: usize) -> Stream {
        let mut rng = ChaCha8Rng::seed_from_u64(SEED);
        let ordered = iter::repeat_with(|| (10.0 * rng.random::<f64>()).exp()).take(samples).collect::<Vec<_>>();
        let mean = ordered.iter().sum::<f64>() / samples as f64;
        Stream {
            collection: self,
            values: ordered.iter().copied().chain(NON_FINITE.into_iter().cycle().take(NON_FINITE.len() * NON_FINITE_REPEATS)).collect(),
            variance: ordered.iter().map(|value| (value - mean).powi(2)).sum::<f64>() / (samples - 1) as f64,
            ordered: ordered.into_iter().sorted_unstable_by(f64::total_cmp).collect(),
            mean,
        }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Ties {
    Distinct,
    HeavyTie,
}

impl Ties {
    fn frequencies(self, samples: usize) -> Vec<(f64, usize)> {
        match self {
            Self::Distinct => (0..samples).map(|index| ((index * STRIDE % samples) as f64, 1)).collect(),
            Self::HeavyTie => (0..LEVELS).map(|level| ((level * STRIDE % LEVELS) as f64, samples / LEVELS + usize::from(level < samples % LEVELS))).collect(),
        }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Association {
    Independent,
    Coupled,
}

impl Association {
    fn correlation(self, row: usize, column: usize) -> f64 {
        match (self, row == column) {
            (Self::Independent | Self::Coupled, true) => 1.0,
            (Self::Independent, false) => 0.0,
            (Self::Coupled, false) => COUPLING * COUPLING / COUPLING.mul_add(COUPLING, 1.0),
        }
    }

    fn reading(self, variable: usize, observation: usize) -> f64 {
        match self {
            Self::Independent => hadamard(variable + 1, observation),
            Self::Coupled => COUPLING.mul_add(hadamard(1, observation), hadamard(variable + 2, observation)),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED: u64 = 0x7374_6174_6973_7473;
const SKETCH_SAMPLES: [usize; 2] = [100_000, 10_000_000];
const NON_FINITE: [f64; 2] = [f64::NAN, f64::INFINITY];
const NON_FINITE_REPEATS: usize = 8;
const RANKS: [f64; 7] = [0.001, 0.01, 0.1, 0.5, 0.9, 0.99, 0.999];
const RANK_ERROR: f64 = 0.01;
const QUANTILE_SAMPLES: [usize; 2] = [100_000, 10_000_000];
const LEVELS: usize = 64;
const STRIDE: usize = 7919;
const VARIABLES: [usize; 2] = [10, 1000];
const OBSERVATIONS: usize = 1024;
const COUPLING: f64 = 1.0;
const SALTELLI_SAMPLES: [usize; 2] = [2000, 200_000];
const SOBOL_SEED: u32 = 2024;
const ISHIGAMI: [f64; 2] = [7.0, 0.1];
const SOBOL_SPREAD: f64 = 4.0;
const TRAJECTORIES: [u16; 2] = [10, 1000];
const EFFECTS: [f64; 6] = [1.0, -2.0, 3.0, 0.5, 0.0, 4.0];
const MORRIS_LEVELS: u16 = 4;
const DRAWS: [usize; 2] = [1000, 100_000];
const RESAMPLES: NonZero<usize> = NonZero::new(1000).unwrap();
const CONFIDENCE: f64 = 0.95;
const CRITICAL: f64 = 1.959_963_984_540_054;
const LOCATION: [f64; 2] = [5.0, 2.0];
const CHAINS: usize = 4;
const TUNE: u64 = 500;
const CALIBRATION_DIMENSIONS: usize = 4;
const CALIBRATION_REACH: f64 = 10.0;

static ISHIGAMI_SPACE: LazyLock<NEBTreeMap<&'static str, Bounds>> = LazyLock::new(|| {
    let bounds = must(Bounds::try_new(RangeInclusive { start: -PI, last: PI }));
    nebtm!["x1" => bounds, "x2" => bounds, "x3" => bounds]
});

static UNIT_SPACE: LazyLock<NEBTreeMap<usize, Bounds>> = LazyLock::new(|| {
    let bounds = must(Bounds::try_new(RangeInclusive { start: 0.0, last: 1.0 }));
    must(NEBTreeMap::try_from_map((0..EFFECTS.len()).map(|dimension| (dimension, bounds)).collect()).or_refuse("screening space holds a dimension"))
});

// --- [MODELS] --------------------------------------------------------------------------

struct Stream {
    collection: Collection,
    values: Vec<f64>,
    variance: f64,
    ordered: Vec<f64>,
    mean: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn hadamard(row: usize, column: usize) -> f64 { f64::from((row & column).count_ones() % 2 == 0).mul_add(2.0, -1.0) }

fn ishigami([first, second, third]: [f64; 3]) -> f64 {
    let [sine, quartic] = ISHIGAMI;
    quartic.mul_add(third.powi(4) * first.sin(), sine.mul_add(second.sin().powi(2), first.sin()))
}

fn ishigami_indices() -> [(f64, f64); 3] {
    let [sine, quartic] = ISHIGAMI;
    let first = 0.5 * quartic.mul_add(PI.powi(4) / 5.0, 1.0).powi(2);
    let second = sine * sine / 8.0;
    let joint = quartic * quartic * PI.powi(8) * (18.0_f64.recip() - 50.0_f64.recip());
    let total = first + second + joint;
    [(first / total, (first + joint) / total), (second / total, second / total), (0.0, joint / total)]
}

fn cube(dimensions: usize, span: RangeInclusive<f64>) -> NEBTreeMap<usize, Bounds> {
    let bounds = must(Bounds::try_new(span));
    must(NEBTreeMap::try_from_map((0..dimensions).map(|dimension| (dimension, bounds)).collect()).or_refuse("space holds a dimension"))
}

fn median(frequencies: &[(f64, usize)], samples: usize) -> f64 {
    let ordered = frequencies.iter().copied().sorted_unstable_by(|left, right| left.0.total_cmp(&right.0)).collect::<Vec<_>>();
    let at = |rank: usize| {
        ordered
            .iter()
            .scan(0, |seen, &(value, count)| {
                *seen += count;
                Some((value, *seen))
            })
            .find(|&(_, seen)| seen >= rank)
            .map_or(f64::NAN, |(value, _)| value)
    };
    f64::midpoint(at(samples.div_ceil(2)), at(samples / 2 + 1))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let sketches = iproduct!(Collection::VARIANTS, SKETCH_SAMPLES).map(|(&collection, samples)| {
        let case = Case::new(
            Id::new("sketch", collection.into(), Size::new(samples.strict_cast::<u64>(), "samples")),
            Throughput::Elements(samples.strict_cast::<u64>()),
            move || collection.stream(samples),
            |stream| match stream.collection {
                Collection::Sequential => stream.values.iter().copied().collect::<Summary>(),
                Collection::Parallel => stream.values.par_iter().copied().collect::<Summary>(),
            },
            |stream, summary| {
                let moments: &Variance = summary.as_ref();
                let count = stream.ordered.len();
                Refused::equal(moments.len(), count.strict_cast::<u64>(), "sketch counts every finite sample")?;
                Refused::equal(summary.non_finite(), (stream.values.len() - count).strict_cast::<u64>(), "sketch skips every non-finite sample")?;
                Refused::near(moments.mean(), stream.mean, 1.0e-10 * stream.mean, "sketch holds the exact mean")?;
                Refused::near(moments.sample_variance(), stream.variance, 1.0e-9 * stream.variance, "sketch holds the exact variance")?;
                let sketch = TDigest::from(summary.clone());
                Refused::unless(
                    sketch.min_value().map(f64::to_bits) == stream.ordered.first().map(|value| value.to_bits())
                        && sketch.max_value().map(f64::to_bits) == stream.ordered.last().map(|value| value.to_bits()),
                    "sketch keeps the extrema",
                )?;
                let estimates = sketch.quantiles(&RANKS).or_refuse("sketch answers quantiles")?.or_refuse("sketch holds samples")?;
                iter::zip(&estimates, RANKS).try_for_each(|(estimate, rank)| {
                    Refused::near(stream.ordered.partition_point(|value| value <= estimate) as f64 / count as f64, rank, RANK_ERROR, "sketch quantiles stay within the rank error bound")
                })?;
                Ok(digest(estimates.iter().chain([moments.mean(), moments.sample_variance()].iter()).map(|value| value.to_le_bytes())))
            },
        );
        match collection {
            Collection::Sequential => case.concurrent(),
            Collection::Parallel => case.pooled(),
        }
    });
    let quantiles = iproduct!(Ties::VARIANTS, QUANTILE_SAMPLES).map(|(&ties, samples)| {
        Case::new(
            Id::new("quantile", ties.into(), Size::new(samples.strict_cast::<u64>(), "samples")),
            Throughput::Elements(samples.strict_cast::<u64>()),
            move || {
                let frequencies = ties.frequencies(samples);
                let expected = median(&frequencies, samples);
                (frequencies, expected)
            },
            |(frequencies, _)| quantile(frequencies.iter().copied(), 0.5),
            |(_, expected), found| {
                Refused::near((*found).or_refuse("quantile is defined")?, *expected, 1.0e-9, "quantile returns the median order statistic")?;
                Ok(digest(found.iter().map(|value| value.to_le_bytes())))
            },
        )
    });
    let dependences = iproduct!(Association::VARIANTS, VARIABLES).map(|(&association, variables)| {
        Case::new(
            Id::new("dependence", association.into(), Size::new(variables.strict_cast::<u64>(), "variables")),
            Throughput::Elements(variables.strict_cast::<u64>()),
            move || (association, DMatrix::from_fn(variables, OBSERVATIONS, |variable, observation| association.reading(variable, observation))),
            |(_, points)| dependence(points.as_view(), Dependence::Pearson),
            |(association, points), matrix| {
                Refused::unless(matrix.shape() == (points.nrows(), points.nrows()), "dependence pairs every variable")?;
                matrix.row_iter().enumerate().try_for_each(|(row, entries)| {
                    entries.iter().enumerate().try_for_each(|(column, &actual)| Refused::near(actual, association.correlation(row, column), 1.0e-12, "dependence recovers the planted correlation"))
                })?;
                Ok(digest(matrix.iter().map(|value| value.to_le_bytes())))
            },
        )
        .pooled()
    });
    let sobols = SALTELLI_SAMPLES.into_iter().map(|samples| {
        Case::new(
            Id::new("saltelli", "ishigami", Size::new(samples.strict_cast::<u64>(), "samples")),
            Throughput::Elements(samples.strict_cast::<u64>()),
            move || {
                let points = samples / (ISHIGAMI_SPACE.len().get() + 2);
                let design = Saltelli::new(&ISHIGAMI_SPACE, must(Window::try_new(RangeInclusive { start: 0, last: (points - 1).strict_cast::<u16>() })), SOBOL_SEED);
                let outputs = DMatrix::from_iterator(1, design.points.ncols(), design.points.column_iter().map(|point| ishigami([point[0], point[1], point[2]])));
                (design, outputs, points)
            },
            |(design, outputs, _)| design.indices(outputs.as_view()),
            |(_, _, points), indices| {
                let sensitivity = match indices.as_ref().or_refuse("Saltelli estimates its indices")?.as_slice() {
                    [sensitivity] => sensitivity.as_ref().or_refuse("Ishigami response holds variance"),
                    _ => Err(Refused::from("Saltelli answers one response")),
                }?;
                Refused::equal(sensitivity.non_finite, 0, "Saltelli keeps every group")?;
                let tolerance = SOBOL_SPREAD / (*points as f64).sqrt();
                Iterator::try_collect::<Vec<_>>(&mut iter::zip(sensitivity.dimensions.values(), ishigami_indices()).map(|(estimate, (first, total))| {
                    let variance = estimate.variance.population_variance();
                    let observed = [estimate.first.population_covariance() / variance, estimate.total.mean() / variance];
                    Refused::near(observed[0], first, tolerance, "first-order index matches Ishigami")?;
                    Refused::near(observed[1], total, tolerance, "total-order index matches Ishigami").map(|()| observed)
                }))
                .map(|observed| digest(observed.iter().flatten().map(|value| value.to_le_bytes())))
            },
        )
        .pooled()
    });
    let screenings = TRAJECTORIES.into_iter().map(|trajectories| {
        Case::new(
            Id::new("morris", "linear", Size::new(u64::from(trajectories), "trajectories")),
            Throughput::Elements(u64::from(trajectories)),
            move || {
                let design = Morris::new(
                    &UNIT_SPACE,
                    must(NonZero::new(trajectories).or_refuse("screening takes a trajectory")),
                    None,
                    must(Levels::try_new(MORRIS_LEVELS)),
                    &mut ChaCha8Rng::seed_from_u64(SEED),
                );
                let outputs = DMatrix::from_iterator(1, design.points.ncols(), design.points.column_iter().map(|point| iter::zip(point.iter(), EFFECTS).map(|(&at, effect)| at * effect).sum::<f64>()));
                (design, outputs)
            },
            |(design, outputs)| design.effects(outputs.as_view()),
            |_, effects| {
                let sensitivity = match effects.as_ref().or_refuse("Morris estimates its effects")?.as_slice() {
                    [sensitivity] => sensitivity.as_ref().or_refuse("linear response holds effects"),
                    _ => Err(Refused::from("Morris answers one response")),
                }?;
                iter::zip(sensitivity.dimensions.values(), EFFECTS).try_for_each(|(estimate, effect)| {
                    Refused::near(estimate.signed.mean(), effect, 1.0e-9, "mean effect equals the coefficient")?;
                    Refused::near(estimate.absolute.mean(), effect.abs(), 1.0e-9, "absolute effect equals the coefficient magnitude")
                })?;
                Ok(digest(sensitivity.dimensions.values().into_iter().flat_map(|estimate| [estimate.signed.mean(), estimate.signed.sample_variance()]).map(f64::to_le_bytes)))
            },
        )
        .pooled()
    });
    let resamplings = DRAWS.into_iter().map(|draws| {
        Case::per_call(
            Id::new("bootstrap", "iid", Size::new(draws.strict_cast::<u64>(), "draws")),
            Throughput::Elements(draws.strict_cast::<u64>()),
            move || {
                let mut rng = ChaCha8Rng::seed_from_u64(SEED);
                let [location, scale] = LOCATION;
                let gaussian = iter::repeat_with(|| (-2.0 * (1.0 - rng.random::<f64>()).ln()).sqrt() * (TAU * rng.random::<f64>()).cos()).map(|normal| scale.mul_add(normal, location));
                let sample = must(NEVec::try_from_vec(gaussian.take(draws).collect()).or_refuse("bootstrap sample holds a draw"));
                let moments = sample.iter().copied().collect::<Variance>();
                let half = CRITICAL * moments.sample_variance().sqrt() / (draws as f64).sqrt();
                (sample, [moments.mean() - half, moments.mean() + half], must(OpenUnitInterval::try_new(CONFIDENCE)))
            },
            |_| ChaCha8Rng::seed_from_u64(SEED),
            |(sample, _, confidence), mut rng| {
                bootstrap(
                    &sample.as_nonempty_slice(),
                    |resampled: &mut [f64]| resampled.iter().sum::<f64>() / resampled.len() as f64,
                    NonZero::<usize>::MIN,
                    RESAMPLES,
                    Interval::Percentile,
                    *confidence,
                    &mut rng,
                )
            },
            |(_, [start, last], _), interval| {
                let interval = interval.as_ref().or_refuse("bootstrap resamples the mean")?;
                let tolerance = 0.15 * (last - start) / 2.0;
                Refused::near(interval.start, *start, tolerance, "bootstrap lower bound matches the normal interval")?;
                Refused::near(interval.last, *last, tolerance, "bootstrap upper bound matches the normal interval")?;
                Ok(digest([interval.start, interval.last].map(f64::to_le_bytes)))
            },
        )
        .pooled()
    });
    let calibrations = DRAWS.into_iter().map(|draws| {
        Case::new(
            Id::new("calibration", "iid", Size::new(draws.strict_cast::<u64>(), "draws")),
            Throughput::Elements(draws.strict_cast::<u64>()),
            move || {
                (
                    cube(CALIBRATION_DIMENSIONS, RangeInclusive { start: -CALIBRATION_REACH, last: CALIBRATION_REACH }),
                    DiagNutsSettings { num_tune: TUNE, num_draws: (draws / CHAINS).strict_cast::<u64>(), num_chains: CHAINS, seed: SEED, ..Default::default() },
                    DMatrix::from_fn(CALIBRATION_DIMENSIONS, CHAINS, |dimension, chain| 0.5 * (chain as f64 - dimension as f64) / CHAINS as f64),
                )
            },
            |(space, settings, starts)| {
                calibrate(
                    space,
                    settings,
                    starts.as_view(),
                    |position: &[f64], gradient: &mut [f64]| {
                        iter::zip(gradient.iter_mut(), position).for_each(|(slope, &at)| *slope = -at);
                        -0.5 * position.iter().map(|at| at * at).sum::<f64>()
                    },
                    |_| ControlFlow::Continue(()),
                )
            },
            |(space, settings, _), traces| {
                let traces = traces.as_ref().map_err(|errors| Refused::joined("calibration samples its chains", errors))?;
                let kept = traces.iter().map(|trace| trace.draws.ncols()).sum::<usize>();
                Refused::equal(kept.strict_cast::<u64>(), settings.num_draws * CHAINS.strict_cast::<u64>(), "calibration keeps every draw")?;
                let diagnostics = convergence(space, traces).or_refuse("calibration diagnoses its chains")?;
                diagnostics.values().into_iter().try_for_each(|diagnostic| {
                    Refused::unless(diagnostic.rhat <= 1.05, "split R-hat stays near one")?;
                    Refused::unless(diagnostic.ess_bulk >= kept as f64 / 4.0, "bulk ESS stays near the draw count")
                })?;
                Ok(digest(traces.iter().flat_map(|trace| trace.draws.iter().map(|value| value.to_le_bytes()))))
            },
        )
        .pooled()
    });
    sketches.chain(quantiles).chain(dependences).chain(sobols).chain(screenings).chain(resamplings).chain(calibrations)
}
