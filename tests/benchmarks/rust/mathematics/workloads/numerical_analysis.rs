use core::f64::consts::PI;
use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use itertools::{Itertools as _, iproduct};
use nalgebra::{DMatrix, DVector, Matrix2xX};
use ndarray::{Array1, Array2, Array3, Axis};
use nonempty_collections::{NEVec, nev};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_numerical_analysis::quadrature::{Domain, Settings, integrate};
use rasm_numerical_analysis::roots::SearchControl;
use rasm_numerical_analysis::scattered::{Interpolant, Kernel, Kriging, interpolate, triangulate};
use rasm_numerical_analysis::splines::{Extrapolation, GridAxis, Method, Reading, Spline};
use rasm_numerical_analysis::{Observations, Prediction, roots};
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

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
enum Extent {
    #[strum(serialize = "1d")]
    Line,
    #[strum(serialize = "3d")]
    Volume,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Profile {
    Smooth,
    Peaked,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED: u64 = 0x616E_616C_7973_6973;
const INTERPOLATING: Method = Method::Smoothing(Some(NormalizedF64::ONE));
const BREAKS: usize = 1024;
const AXIS_SITES: usize = 8;
const KRIGING_SITES: [usize; 2] = [50, 5000];
const KRIGING_LENGTH: f64 = 0.6;
const KRIGING_VARIANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0);
const SCATTERED_MARGIN: f64 = 0.01;
const QUADRATURE_REACH: f64 = 60.0;

// --- [MODELS] --------------------------------------------------------------------------

enum Samples {
    Curve(Observations),
    Surface { axes: [Array1<f64>; 2], values: Array2<f64> },
}

struct Probe {
    spline: Spline,
    expected: DVector<f64>,
    queries: DMatrix<f64>,
    readings: Vec<Reading>,
    tolerance: f64,
}

struct Moments {
    domain: NEVec<Domain>,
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
            observations: must(Observations::new(sites, values, None).map_err(Refused::joining("field sites and values pair"))),
            queries: DMatrix::from_fn(2, 256, |row, query| 1.1_f64.mul_add(2.0_f64.mul_add(rng.random::<f64>(), -1.0), centers[query % 2][row])),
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
        Refused::unless(prediction.variance.iter().all(|&variance| variance.is_finite() && variance >= 0.0), "kriging variance stays finite and nonnegative")?;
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
    Case::new(
        iproduct!(Fit::VARIANTS, [256_usize, 25_600]),
        |(&fit, sites)| Id::new("spline-fit", fit.into(), Size::new(sites.strict_cast::<u64>(), "sites")),
        |(&fit, sites)| {
            let mut rng = ChaCha8Rng::seed_from_u64(SEED);
            let samples = match fit {
                Fit::Monotone => {
                    let located = DMatrix::from_iterator(1, sites, (0..sites).map(jittered(&mut rng, sites)));
                    Observations::new(located.clone(), located.map(cubic), None).map(Samples::Curve)
                }
                Fit::Smoothing => {
                    let side = sites.isqrt();
                    let axes = [Array1::from_shape_fn(side, jittered(&mut rng, side)), Array1::from_shape_fn(side, jittered(&mut rng, side))];
                    Ok(Samples::Surface { values: &axes[0].mapv(cubic).insert_axis(Axis(1)) * &axes[1].mapv(cubic), axes })
                }
            };
            must(samples.map_err(Refused::joining("jittered sites and their cubic samples pair")))
        },
        |samples| match samples {
            Samples::Curve(observations) => Spline::curve(observations, Method::Monotone, None, SearchControl::default()),
            Samples::Surface { axes: [across, along], values } => Spline::grid(
                nev![GridAxis { sites: across.view(), method: INTERPOLATING, .. }, GridAxis { sites: along.view(), method: INTERPOLATING, .. }].as_nonempty_slice(),
                values.view(),
                SearchControl::default(),
            ),
        },
        |samples, spline| {
            let spline = spline.as_ref().map_err(Refused::joining("spline fits the samples"))?;
            let (located, expected) = match samples {
                Samples::Curve(observations) => (observations.sites.clone(), DVector::from_column_slice(observations.values.as_slice())),
                Samples::Surface { axes: [across, along], values } => (
                    DMatrix::from_iterator(2, values.len(), iproduct!(across.iter(), along.iter()).flat_map(<[&f64; 2]>::from).copied()),
                    DVector::from_iterator(values.len(), values.iter().copied()),
                ),
            };
            let values =
                spline.evaluate(located.as_view(), &vec![Reading::Value; located.nrows()], Extrapolation::Refuse).map_err(Refused::joining("spline answers its own sites"))?;
            Refused::equal(values.len(), expected.len(), "spline answers every site")?;
            iter::zip(values.iter(), expected.iter()).try_for_each(|(&actual, &exact)| Refused::near(actual, exact, 1.0e-9, "spline reproduces every cubic sample"))?;
            Ok(digest(spline.coefficients.iter().map(|value| value.to_le_bytes())))
        },
    )
    .chain(
        Case::new(
            iproduct!(Extent::VARIANTS, [10_000_usize, 1_000_000]),
            |(&extent, queries)| Id::new("spline-evaluate", extent.into(), Size::new(queries.strict_cast::<u64>(), "sites")),
            |(&extent, queries)| {
                let mut rng = ChaCha8Rng::seed_from_u64(SEED);
                let dimensions = match extent {
                    Extent::Line => 1,
                    Extent::Volume => 3,
                };
                let sites = DMatrix::from_fn(dimensions, queries, |_, _| rng.random::<f64>());
                let (spline, expected, tolerance) = match extent {
                    Extent::Line => {
                        let breaks = DMatrix::from_fn(1, BREAKS, |_, column| column as f64 / (BREAKS - 1) as f64);
                        let observations = must(Observations::new(breaks.clone(), breaks.map(f64::exp), None).map_err(Refused::joining("breaks and their exponentials pair")));
                        let spline = must(Spline::curve(&observations, Method::Monotone, None, SearchControl::default()).map_err(Refused::joining("monotone spline fits")));
                        (spline, sites.row(0).transpose().map(f64::exp), 1.0e-6)
                    }
                    Extent::Volume => {
                        let axis = Array1::linspace(0.0, 1.0, AXIS_SITES);
                        let values = Array3::from_shape_fn((AXIS_SITES, AXIS_SITES, AXIS_SITES), |(x, y, z)| trilinear([axis[x], axis[y], axis[z]]));
                        let line = GridAxis { sites: axis.view(), method: INTERPOLATING, .. };
                        (
                            must(Spline::grid(nev![line, line, line].as_nonempty_slice(), values.view(), SearchControl::default()).map_err(Refused::joining("trilinear grid fits"))),
                            DVector::from_iterator(queries, sites.column_iter().map(|site| trilinear([site[0], site[1], site[2]]))),
                            1.0e-9,
                        )
                    }
                };
                Probe { spline, expected, queries: sites, readings: vec![Reading::Value; dimensions], tolerance }
            },
            |probe| probe.spline.evaluate(probe.queries.as_view(), &probe.readings, Extrapolation::Refuse),
            |probe, values| {
                let values = values.as_ref().map_err(Refused::joining("spline evaluates"))?;
                Refused::equal(values.len(), probe.expected.len(), "spline answers every query")?;
                iter::zip(values.iter(), probe.expected.iter()).try_for_each(|(&actual, &exact)| Refused::near(actual, exact, probe.tolerance, "spline reads the analytic samples"))?;
                Ok(digest(values.iter().map(|value| value.to_le_bytes())))
            },
        ),
    )
    .chain(
        Case::new(
            [100_usize, 10_000],
            |count| Id::new("roots", "oscillatory", Size::new(count.strict_cast::<u64>(), "roots")),
            |count| (count, must(Bounds::try_new(RangeInclusive { start: 0.1, last: (count as f64 + 0.5) * PI })), must(NonZero::new(count * 16).or_refuse("root search takes a step"))),
            |(_, interval, steps)| roots::bracketed(f64::sin, *interval, *steps, Some(as_const!(StrictlyPositiveFinite, 1.0e-10)), SearchControl::default()),
            |&(count, ..), found| {
                let found = found.as_ref().map_err(Refused::joining("search brackets its roots"))?;
                Refused::equal(found.len(), count, "search finds every root")?;
                found.iter().enumerate().try_for_each(|(index, &root)| Refused::near(root, (index + 1) as f64 * PI, 1.0e-7, "roots fall on multiples of pi"))?;
                Ok(digest(found.iter().map(|root| root.to_le_bytes())))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            iproduct!(Profile::VARIANTS, [10_usize, 1000]),
            |(&profile, integrands)| Id::new("quadrature", profile.into(), Size::new(integrands.strict_cast::<u64>(), "integrands")),
            |(&profile, integrands)| {
                let rate = match profile {
                    Profile::Smooth => 1.0_f64,
                    Profile::Peaked => 1.0e3,
                };
                let exponents = Vec::from_fn(integrands, |index| 3.0_f64.mul_add(index as f64 / (integrands - 1) as f64, 1.0));
                Moments {
                    domain: must(
                        NEVec::try_from_vec(
                            [0.0, QUADRATURE_REACH / rate, QUADRATURE_REACH]
                                .into_iter()
                                .dedup()
                                .tuple_windows()
                                .map(|(start, last)| Domain::Box(nev![must(Bounds::try_new(RangeInclusive { start, last }))]))
                                .collect(),
                        )
                        .or_refuse("quadrature domain holds a part"),
                    ),
                    offsets: exponents.iter().map(|&exponent| (exponent + 1.0).mul_add(rate.ln(), -exponent.ln_gamma().0)).collect(),
                    exponents,
                    rate,
                }
            },
            |moments| {
                let density = |((&exponent, &offset), at): ((&f64, &f64), f64)| exponent.mul_add(at.ln(), moments.rate.mul_add(-at, offset)).exp();
                integrate(
                    |site| DVector::from_iterator(moments.exponents.len(), iter::zip(&moments.exponents, &moments.offsets).zip(iter::repeat(site[0])).map(density)),
                    moments.domain.clone(),
                    Settings { absolute: Some(as_const!(StrictlyPositiveFinite, 1.0e-9)), limit: const { NonZero::new(400).unwrap() }, .. },
                    |value: &f64| value.abs(),
                )
            },
            |moments, integral| {
                let integral = integral.as_ref().map_err(Refused::joining("quadrature converges"))?;
                Refused::equal(integral.estimate.len(), moments.exponents.len(), "quadrature answers every integrand")?;
                iter::zip(integral.estimate.iter(), &moments.exponents).try_for_each(|(&actual, &exponent)| Refused::near(actual, exponent, 1.0e-7, "normalized gamma moment equals its exponent"))?;
                Ok(digest(integral.estimate.iter().map(|value| value.to_le_bytes())))
            },
        ),
    )
    .chain(
        Case::new(
            KRIGING_SITES,
            |points| Id::new("kriging-fit", "gaussian", Size::new(points.strict_cast::<u64>(), "sites")),
            Field::new,
            |field| Kriging::fit(&field.observations, Kernel::Gaussian, &field.lengths, KRIGING_VARIANCE, None, field.drift.clone()),
            |field, model| {
                let model = model.as_ref().map_err(Refused::joining("kriging fits"))?;
                field.reproduced(&model.predict(field.queries.as_view()).map_err(Refused::joining("kriging predicts"))?)
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            KRIGING_SITES,
            |points| Id::new("kriging-predict", "gaussian", Size::new(points.strict_cast::<u64>(), "sites")),
            |points| {
                let field = Field::new(points);
                let model = must(Kriging::fit(&field.observations, Kernel::Gaussian, &field.lengths, KRIGING_VARIANCE, None, field.drift.clone()).map_err(Refused::joining("kriging fits")));
                (field, model)
            },
            |(field, model)| model.predict(field.queries.as_view()),
            |(field, _), predictions| field.reproduced(predictions.as_ref().map_err(Refused::joining("kriging predicts"))?),
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            [1000_usize, 100_000],
            |points| Id::new("scattered-interpolate", "uniform", Size::new(points.strict_cast::<u64>(), "sites")),
            |points| {
                let mut rng = ChaCha8Rng::seed_from_u64(SEED);
                let sites = Matrix2xX::from_iterator(points + 4, iter::chain([0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 1.0], iter::repeat_with(|| rng.random::<f64>()).take(2 * points)));
                let values = DVector::from_iterator(sites.ncols(), sites.column_iter().map(|site| plane(site[0], site[1])));
                let queries = Matrix2xX::from_iterator(points, iter::repeat_with(|| 2.0_f64.mul_add(-SCATTERED_MARGIN, 1.0).mul_add(rng.random::<f64>(), SCATTERED_MARGIN)).take(2 * points));
                (must(triangulate(sites.as_view(), values.as_view()).map_err(Refused::joining("scattered sites triangulate"))), queries)
            },
            |(triangulation, queries)| interpolate(triangulation, queries.as_view(), Interpolant::NaturalNeighbor),
            |(_, queries), values| {
                let values = values.as_ref().map_err(Refused::joining("interpolation runs"))?;
                Refused::equal(values.len(), queries.ncols(), "interpolation answers every query")?;
                iter::zip(values, queries.column_iter()).try_for_each(|(value, query)| {
                    Refused::near(value.or_refuse("queries inside the hull interpolate")?, plane(query[0], query[1]), 1.0e-9, "natural neighbors reproduce the linear field")
                })?;
                Ok(digest(values.iter().flatten().map(|value| value.to_le_bytes())))
            },
        )
        .map(Case::pooled),
    )
}
