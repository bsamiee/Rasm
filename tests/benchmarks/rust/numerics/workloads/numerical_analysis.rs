use core::f64::consts::PI;
use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use itertools::iproduct;
use nalgebra::{DMatrix, DVector, Matrix2xX};
use ndarray::{Array1, Array2, Array3};
use nonempty_collections::nev;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_numerical_analysis::{
    Domain, Extrapolation, GridAxis, Interpolant, Kernel, Method, Observations, Prediction, Reading, Settings, Spline, curve, evaluate, grid, integrate, interpolate, krige, predict, roots,
    triangulate,
};
use rasm_stats::Bounds;
use strict_num::NormalizedF64;
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Fit {
    Monotone,
    Smoothing,
}

impl Fit {
    fn samples(self, sites: usize) -> Samples {
        let mut rng = ChaCha8Rng::seed_from_u64(SEED);
        match self {
            Self::Monotone => {
                let mut position = jittered(&mut rng, sites);
                let located = DMatrix::from_fn(1, sites, |_, column| position(column));
                Samples::Curve(must(Observations::new(located.clone(), located.map(cubic), None).map_err(|errors| Refused::joined("jittered sites and their cubic samples pair", errors))))
            }
            Self::Smoothing => {
                let side = sites.isqrt();
                let axes = [(); 2].map(|()| Array1::from_shape_fn(side, jittered(&mut rng, side)));
                let values = Array2::from_shape_fn((side, side), |(row, column)| cubic(axes[0][row]) * cubic(axes[1][column]));
                Samples::Surface { axes, values }
            }
        }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
enum Extent {
    #[strum(serialize = "1d")]
    Line,
    #[strum(serialize = "3d")]
    Volume,
}

impl Extent {
    fn probe(self, queries: usize) -> Probe {
        let mut rng = ChaCha8Rng::seed_from_u64(SEED);
        match self {
            Self::Line => {
                let breaks = DMatrix::from_fn(1, BREAKS, |_, column| column as f64 / (BREAKS - 1) as f64);
                let observations = must(Observations::new(breaks.clone(), breaks.map(f64::exp), None).map_err(|errors| Refused::joined("breaks and their exponentials pair", errors)));
                let sites = DMatrix::from_fn(1, queries, |_, _| rng.random::<f64>());
                Probe {
                    spline: must(curve(&observations, Method::Monotone, None, (None, None)).map_err(|errors| Refused::joined("monotone spline fits", errors))),
                    expected: sites.row(0).transpose().map(f64::exp),
                    queries: sites,
                    readings: vec![Reading::Value],
                    tolerance: 1.0e-6,
                }
            }
            Self::Volume => {
                let axis = Array1::linspace(0.0, 1.0, AXIS_SITES);
                let values = Array3::from_shape_fn((AXIS_SITES, AXIS_SITES, AXIS_SITES), |(x, y, z)| trilinear([axis[x], axis[y], axis[z]]));
                let line = GridAxis { sites: axis.view(), method: INTERPOLATING, .. };
                let sites = DMatrix::from_fn(3, queries, |_, _| rng.random::<f64>());
                Probe {
                    spline: must(grid(nev![line, line, line].as_nonempty_slice(), values.view(), (None, None)).map_err(|errors| Refused::joined("trilinear grid fits", errors))),
                    expected: DVector::from_iterator(queries, sites.column_iter().map(|site| trilinear([site[0], site[1], site[2]]))),
                    queries: sites,
                    readings: vec![Reading::Value; 3],
                    tolerance: 1.0e-9,
                }
            }
        }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Profile {
    Smooth,
    Peaked,
}

impl Profile {
    fn moments(self, integrands: usize) -> Moments {
        let rate = match self {
            Self::Smooth => 1.0_f64,
            Self::Peaked => 1.0e3,
        };
        let exponents = (0..integrands).map(|index| 3.0_f64.mul_add(index as f64 / (integrands - 1) as f64, 1.0)).collect::<Vec<_>>();
        Moments {
            domain: [Domain::Box(nev![must(Bounds::try_new(RangeInclusive { start: 0.0, last: QUADRATURE_REACH }))])],
            offsets: exponents.iter().map(|&exponent| (exponent + 1.0).mul_add(rate.ln(), -exponent.ln_gamma().0)).collect(),
            exponents,
            rate,
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED: u64 = 0x616E_616C_7973_6973;
const INTERPOLATING: Method = Method::Smoothing(Some(NormalizedF64::ONE));
const FIT_SITES: [usize; 2] = [256, 25_600];
const QUERY_SITES: [usize; 2] = [10_000, 1_000_000];
const BREAKS: usize = 1024;
const AXIS_SITES: usize = 8;
const ROOTS: [usize; 2] = [100, 10_000];
const ROOT_STEPS: usize = 16;
const ROOT_TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-10);
const INTEGRANDS: [usize; 2] = [10, 1000];
const QUADRATURE_REACH: f64 = 60.0;
const QUADRATURE_ABSOLUTE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-9);
const QUADRATURE_LIMIT: NonZero<usize> = NonZero::new(400).unwrap();
const KRIGING_SITES: [usize; 2] = [50, 5000];
const KRIGING_QUERIES: usize = 256;
const KRIGING_LENGTH: f64 = 0.6;
const KRIGING_VARIANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0);
const SCATTERED_SITES: [usize; 2] = [1000, 100_000];
const SCATTERED_MARGIN: f64 = 0.01;

// --- [MODELS] --------------------------------------------------------------------------

enum Samples {
    Curve(Observations),
    Surface { axes: [Array1<f64>; 2], values: Array2<f64> },
}

impl Samples {
    fn located(&self) -> (DMatrix<f64>, DVector<f64>) {
        match self {
            Self::Curve(observations) => (observations.sites.clone(), DVector::from_column_slice(observations.values.as_slice())),
            Self::Surface { axes: [across, along], values } => (
                DMatrix::from_iterator(2, values.len(), iproduct!(across.iter(), along.iter()).flat_map(<[&f64; 2]>::from).copied()),
                DVector::from_iterator(values.len(), iproduct!(0..across.len(), 0..along.len()).map(|cell| values[<[usize; 2]>::from(cell)])),
            ),
        }
    }
}

struct Probe {
    spline: Spline,
    expected: DVector<f64>,
    queries: DMatrix<f64>,
    readings: Vec<Reading>,
    tolerance: f64,
}

struct Moments {
    domain: [Domain; 1],
    offsets: Vec<f64>,
    exponents: Vec<f64>,
    rate: f64,
}

struct Field {
    observations: Observations,
    queries: DMatrix<f64>,
    centers: [[f64; 2]; 2],
    lengths: [StrictlyPositiveFinite; 2],
    drift: DMatrix<u8>,
}

impl Field {
    fn new(points: usize) -> Self {
        let (side, mut rng) = (points.isqrt() + 1, ChaCha8Rng::seed_from_u64(SEED));
        let sites = DMatrix::from_fn(2, points, |row, point| 0.24_f64.mul_add(rng.random::<f64>() - 0.5, [point % side, point / side][row] as f64));
        let centers = [points / 3, points * 2 / 3].map(|point| [sites[(0, point)], sites[(1, point)]]);
        let values = DMatrix::from_iterator(1, points, sites.column_iter().map(|site| radial(centers, site[0], site[1])));
        Self {
            observations: must(Observations::new(sites, values, None).map_err(|errors| Refused::joined("field sites and values pair", errors))),
            queries: DMatrix::from_fn(2, KRIGING_QUERIES, |row, query| 1.1_f64.mul_add(2.0_f64.mul_add(rng.random::<f64>(), -1.0), centers[query % 2][row])),
            centers,
            lengths: [as_const!(StrictlyPositiveFinite, KRIGING_LENGTH); 2],
            drift: DMatrix::zeros(2, 1),
        }
    }

    fn reproduced(&self, predictions: &[Prediction<f64>]) -> Result<u64, Refused> {
        let prediction = match predictions {
            [prediction] => Ok(prediction),
            _ => Err(Refused::from("kriging predicts one response")),
        }?;
        Refused::equal(prediction.mean.len(), self.queries.ncols(), "kriging answers every query")?;
        iter::zip(prediction.mean.iter(), self.queries.column_iter())
            .try_for_each(|(&actual, query)| Refused::near(actual, radial(self.centers, query[0], query[1]), 1.0e-7, "kriging reproduces the radial field"))?;
        Refused::unless(prediction.variance.iter().all(|variance| variance.is_finite() && *variance >= 0.0), "kriging variance stays finite and nonnegative")?;
        Ok(digest(prediction.mean.iter().chain(prediction.variance.iter()).map(|value| value.to_le_bytes())))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn cubic(at: f64) -> f64 { at.mul_add(at * at, at) }

fn trilinear([x, y, z]: [f64; 3]) -> f64 { (1.0 + x) * (2.0 + y) * (3.0 + z) }

fn plane(x: f64, y: f64) -> f64 { 2.0_f64.mul_add(x, (-3.0_f64).mul_add(y, 5.0)) }

fn radial(centers: [[f64; 2]; 2], x: f64, y: f64) -> f64 {
    let [first, second] = centers.map(|[cx, cy]| (-0.5 * (x - cx).mul_add(x - cx, (y - cy).powi(2)) / KRIGING_LENGTH.powi(2)).exp());
    2.3 + first - second
}

fn jittered(rng: &mut ChaCha8Rng, sites: usize) -> impl FnMut(usize) -> f64 { move |index| (index as f64 + 0.3_f64.mul_add(rng.random::<f64>(), 0.35)) / sites as f64 }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let fits = iproduct!(Fit::VARIANTS, FIT_SITES).map(|(&fit, sites)| {
        Case::new(
            Id::new("spline-fit", fit.into(), Size::new(sites.strict_cast::<u64>(), "sites")),
            Throughput::Elements(sites.strict_cast::<u64>()),
            move || fit.samples(sites),
            |samples| match samples {
                Samples::Curve(observations) => curve(observations, Method::Monotone, None, (None, None)),
                Samples::Surface { axes: [across, along], values } => {
                    let [across, along] = [across, along].map(|axis| GridAxis { sites: axis.view(), method: INTERPOLATING, .. });
                    grid(nev![across, along].as_nonempty_slice(), values.view(), (None, None))
                }
            },
            |samples, spline| {
                let spline = spline.as_ref().map_err(|errors| Refused::joined("spline fits the samples", errors))?;
                let (located, expected) = samples.located();
                let values =
                    evaluate(spline, located.as_view(), &vec![Reading::Value; located.nrows()], Extrapolation::Refuse).map_err(|errors| Refused::joined("spline answers its own sites", errors))?;
                Refused::equal(values.len(), expected.len(), "spline answers every site")?;
                iter::zip(values.iter(), expected.iter()).try_for_each(|(&actual, &exact)| Refused::near(actual, exact, 1.0e-9, "spline reproduces every cubic sample"))?;
                Ok(digest(spline.coefficients.iter().map(|value| value.to_le_bytes())))
            },
        )
        .concurrent()
    });
    let evaluations = iproduct!(Extent::VARIANTS, QUERY_SITES).map(|(&extent, queries)| {
        Case::new(
            Id::new("spline-evaluate", extent.into(), Size::new(queries.strict_cast::<u64>(), "sites")),
            Throughput::Elements(queries.strict_cast::<u64>()),
            move || extent.probe(queries),
            |probe| evaluate(&probe.spline, probe.queries.as_view(), &probe.readings, Extrapolation::Refuse),
            |probe, values| {
                let values = values.as_ref().map_err(|errors| Refused::joined("spline evaluates", errors))?;
                Refused::equal(values.len(), probe.expected.len(), "spline answers every query")?;
                iter::zip(values.iter(), probe.expected.iter()).try_for_each(|(&actual, &exact)| Refused::near(actual, exact, probe.tolerance, "spline reads the analytic samples"))?;
                Ok(digest(values.iter().map(|value| value.to_le_bytes())))
            },
        )
        .concurrent()
    });
    let searches = ROOTS.into_iter().map(|count| {
        Case::new(
            Id::new("roots", "oscillatory", Size::new(count.strict_cast::<u64>(), "roots")),
            Throughput::Elements(count.strict_cast::<u64>()),
            move || (count, must(Bounds::try_new(RangeInclusive { start: 0.1, last: (count as f64 + 0.5) * PI })), must(NonZero::new(count * ROOT_STEPS).or_refuse("root search takes a step"))),
            |(_, interval, steps)| roots::bracketed(f64::sin, *interval, *steps, Some(ROOT_TOLERANCE), (None, None)),
            |(count, _, _), found| {
                let found = found.as_ref().map_err(|errors| Refused::joined("search brackets its roots", errors))?;
                Refused::equal(found.len(), *count, "search finds every root")?;
                found.iter().enumerate().try_for_each(|(index, &root)| Refused::near(root, (index + 1) as f64 * PI, 1.0e-7, "roots fall on multiples of pi"))?;
                Ok(digest(found.iter().map(|root| root.to_le_bytes())))
            },
        )
        .pooled()
    });
    let quadratures = iproduct!(Profile::VARIANTS, INTEGRANDS).map(|(&profile, integrands)| {
        Case::new(
            Id::new("quadrature", profile.into(), Size::new(integrands.strict_cast::<u64>(), "integrands")),
            Throughput::Elements(integrands.strict_cast::<u64>()),
            move || profile.moments(integrands),
            |moments| {
                integrate(
                    |site| {
                        DVector::from_iterator(
                            moments.exponents.len(),
                            iter::zip(&moments.exponents, &moments.offsets).map(|(&exponent, &offset)| exponent.mul_add(site[0].ln(), moments.rate.mul_add(-site[0], offset)).exp()),
                        )
                    },
                    moments.domain.clone(),
                    Settings { absolute: Some(QUADRATURE_ABSOLUTE), limit: QUADRATURE_LIMIT, .. },
                    |value: &f64| value.abs(),
                )
            },
            |moments, integral| {
                let integral = integral.as_ref().map_err(|errors| Refused::joined("quadrature converges", errors))?;
                Refused::equal(integral.estimate.len(), moments.exponents.len(), "quadrature answers every integrand")?;
                iter::zip(integral.estimate.iter(), &moments.exponents).try_for_each(|(&actual, &exponent)| Refused::near(actual, exponent, 1.0e-7, "normalized gamma moment equals its exponent"))?;
                Ok(digest(integral.estimate.iter().map(|value| value.to_le_bytes())))
            },
        )
        .concurrent()
    });
    let fittings = KRIGING_SITES.into_iter().map(|points| {
        Case::new(
            Id::new("kriging-fit", "gaussian", Size::new(points.strict_cast::<u64>(), "sites")),
            Throughput::Elements(points.strict_cast::<u64>()),
            move || Field::new(points),
            |field| krige(&field.observations, Kernel::Gaussian, &field.lengths, KRIGING_VARIANCE, None, field.drift.clone()),
            |field, model| {
                let model = model.as_ref().map_err(|errors| Refused::joined("kriging fits", errors))?;
                field.reproduced(&predict(model, field.queries.as_view()).map_err(|errors| Refused::joined("kriging predicts", errors))?)
            },
        )
        .pooled()
    });
    let predictions = KRIGING_SITES.into_iter().map(|points| {
        Case::new(
            Id::new("kriging-predict", "gaussian", Size::new(points.strict_cast::<u64>(), "sites")),
            Throughput::Elements(points.strict_cast::<u64>()),
            move || {
                let field = Field::new(points);
                let model = must(krige(&field.observations, Kernel::Gaussian, &field.lengths, KRIGING_VARIANCE, None, field.drift.clone()).map_err(|errors| Refused::joined("kriging fits", errors)));
                (field, model)
            },
            |(field, model)| predict(model, field.queries.as_view()),
            |(field, _), predictions| field.reproduced(predictions.as_ref().map_err(|errors| Refused::joined("kriging predicts", errors))?),
        )
        .pooled()
    });
    let interpolations = SCATTERED_SITES.into_iter().map(|points| {
        Case::new(
            Id::new("scattered-interpolate", "uniform", Size::new(points.strict_cast::<u64>(), "sites")),
            Throughput::Elements(points.strict_cast::<u64>()),
            move || {
                let mut rng = ChaCha8Rng::seed_from_u64(SEED);
                let sites = Matrix2xX::from_iterator(points + 4, [0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 1.0].into_iter().chain(iter::repeat_with(|| rng.random::<f64>()).take(2 * points)));
                let values = DVector::from_iterator(sites.ncols(), sites.column_iter().map(|site| plane(site[0], site[1])));
                let queries = Matrix2xX::from_iterator(points, iter::repeat_with(|| 2.0_f64.mul_add(-SCATTERED_MARGIN, 1.0).mul_add(rng.random::<f64>(), SCATTERED_MARGIN)).take(2 * points));
                (must(triangulate(sites.as_view(), values.as_view()).map_err(|errors| Refused::joined("scattered sites triangulate", errors))), queries)
            },
            |(triangulation, queries)| interpolate(triangulation, queries.as_view(), Interpolant::NaturalNeighbor),
            |(_, queries), values| {
                let values = values.as_ref().map_err(|errors| Refused::joined("interpolation runs", errors))?;
                Refused::equal(values.len(), queries.ncols(), "interpolation answers every query")?;
                iter::zip(values, queries.column_iter()).try_for_each(|(value, query)| {
                    Refused::near(value.or_refuse("queries inside the hull interpolate")?, plane(query[0], query[1]), 1.0e-9, "natural neighbors reproduce the linear field")
                })?;
                Ok(digest(values.iter().flatten().map(|value| value.to_le_bytes())))
            },
        )
        .pooled()
    });
    fits.chain(evaluations).chain(searches).chain(quadratures).chain(fittings).chain(predictions).chain(interpolations)
}
