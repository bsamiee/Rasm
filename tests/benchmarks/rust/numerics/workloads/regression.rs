use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use criterion::Throughput;
use itertools::iproduct;
use nalgebra::{DMatrix, DVector, DVectorView};
use nonempty_collections::{NEBTreeMap, nebtm};
use num_dual::DualNum;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_numerical_analysis::Observations;
use rasm_regression::{Estimate, Estimator, Loss, Model, Options, Separable, evaluate, fit, least_squares, separable, total_degree, uncertainty};
use rasm_stats::Bounds;
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Weighting {
    Weighted,
    Huber,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Fitting {
    Joint,
    #[strum(serialize = "projection")]
    VariableProjection,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Sandwich {
    Hc3,
    NeweyWest,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED: u64 = 0x7265_6772_6573_7321;
const SAMPLES: [usize; 2] = [1024, 102_400];
const DIMENSIONS: usize = 3;
const DEGREE: u8 = 2;
const STARTS: usize = 4;
const DECAY: [f64; 3] = [0.8, 2.5, 4.0];
const LAGS: NonZero<usize> = NonZero::new(8).unwrap();

// --- [MODELS] --------------------------------------------------------------------------

struct Exponential;

impl Model for Exponential {
    fn evaluate<D>(&self, site: DVectorView<'_, D>, parameters: DVectorView<'_, D>) -> D
    where D: DualNum<Primitive = f64> {
        parameters[1].clone() + parameters[2].clone() * (-(parameters[0].clone() * site[0].clone())).exp()
    }
}

impl Separable for Exponential {
    fn terms(&self) -> usize { 2 }

    fn basis<D>(&self, site: DVectorView<'_, D>, shape: DVectorView<'_, D>, term: usize) -> D
    where D: DualNum<Primitive = f64> {
        match term {
            0 => D::from(1.0),
            _ => (-(shape[0].clone() * site[0].clone())).exp(),
        }
    }
}

struct Surface {
    weighting: Weighting,
    observations: Observations,
    exponents: DMatrix<u8>,
    clean: DMatrix<f64>,
}

struct Decay {
    starts: DMatrix<f64>,
    fitting: Fitting,
    observations: Observations,
    space: NEBTreeMap<usize, Bounds>,
}

struct Residuals {
    sandwich: Sandwich,
    estimate: Estimate,
    design: DMatrix<f64>,
    response: DVector<f64>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn quadric(site: DVectorView<'_, f64>) -> f64 {
    let (x, y, z) = (site[0], site[1], site[2]);
    (0.25 * z).mul_add(z, (0.4 * x).mul_add(y, 0.1_f64.mul_add(z, 0.8_f64.mul_add(-y, 1.2_f64.mul_add(x, 2.0)))))
}

fn scattered(rng: &mut ChaCha8Rng, samples: usize) -> DMatrix<f64> { DMatrix::from_fn(DIMENSIONS, samples, |_, _| rng.random_range(-1.0..1.0)) }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let polynomials = iproduct!(Weighting::VARIANTS, SAMPLES).map(|(&weighting, samples)| {
        Case::new(
            Id::new("polynomial", weighting.into(), Size::new(samples.strict_cast::<u64>(), "samples")),
            Throughput::Elements(samples.strict_cast::<u64>()),
            move || {
                let sites = scattered(&mut ChaCha8Rng::seed_from_u64(SEED), samples);
                let clean = DMatrix::from_iterator(1, samples, sites.column_iter().map(quadric));
                let measured = DMatrix::from_fn(1, samples, |_, sample| {
                    let outlier = 15.0;
                    clean[(0, sample)]
                        + match (weighting, sample % 71, sample % 2) {
                            (Weighting::Huber, 0, 0) => outlier,
                            (Weighting::Huber, 0, _) => -outlier,
                            (Weighting::Weighted | Weighting::Huber, ..) => 0.0,
                        }
                });
                let weights = DVector::from_fn(samples, |sample, _| ((sample % 9) as f64).mul_add(0.25, 0.5));
                Surface {
                    weighting,
                    observations: must(Observations::new(sites, measured, Some(weights)).map_err(|errors| Refused::joined("surface sites and responses pair", errors))),
                    exponents: total_degree(DIMENSIONS, DEGREE),
                    clean,
                }
            },
            |surface| {
                let options = match surface.weighting {
                    Weighting::Weighted => Options { .. },
                    Weighting::Huber => Options { loss: Loss::Huber(as_const!(StrictlyPositiveFinite, 0.05)), .. },
                };
                fit(&surface.observations, surface.exponents.clone(), options, (None, None))
            },
            |surface, fitted| {
                let (polynomial, estimate) = fitted.as_ref().map_err(|errors| Refused::joined("polynomial fits", errors))?;
                Refused::equal(estimate.rank(), surface.exponents.ncols(), "design rank equals the independent basis")?;
                let predictions = evaluate(polynomial, &surface.observations.sites).map_err(|errors| Refused::joined("polynomial evaluates its sites", errors))?;
                Refused::unless(predictions.shape() == surface.clean.shape(), "fit predicts every sample")?;
                let tolerance = match surface.weighting {
                    Weighting::Weighted => 1.0e-7,
                    Weighting::Huber => 0.02,
                };
                iter::zip(predictions.iter(), surface.clean.iter()).try_for_each(|(&actual, &clean)| Refused::near(actual, clean, tolerance, "fit recovers the uncontaminated response"))?;
                Ok(digest(polynomial.coefficients.iter().map(|value| value.to_le_bytes())))
            },
        )
        .concurrent()
    });
    let nonlinear = iproduct!(Fitting::VARIANTS, SAMPLES).map(|(&fitting, samples)| {
        Case::new(
            Id::new("nonlinear-fit", fitting.into(), Size::new(samples.strict_cast::<u64>(), "samples")),
            Throughput::Elements(samples.strict_cast::<u64>()),
            move || {
                let sites = DMatrix::from_fn(1, samples, |_, sample| 6.0 * sample as f64 / (samples - 1) as f64);
                let values = sites.map(|site| DECAY[2].mul_add((-DECAY[0] * site).exp(), DECAY[1]));
                let [decay, offset, amplitude] = [(0.05, 2.0), (0.0, 5.0), (0.0, 8.0)].map(|(start, last)| must(Bounds::try_new(RangeInclusive { start, last })));
                let space = match fitting {
                    Fitting::Joint => nebtm![0 => decay, 1 => offset, 2 => amplitude],
                    Fitting::VariableProjection => NEBTreeMap::new(0, decay),
                };
                let spans = [(1.8_f64, 0.1), (3.0, 1.0), (5.0, 1.5)];
                Decay {
                    starts: DMatrix::from_fn(space.len().get(), STARTS, |row, start| {
                        let (span, floor) = spans[row];
                        span.mul_add((start + 1) as f64 / (STARTS + 1) as f64, floor)
                    }),
                    fitting,
                    observations: must(Observations::new(sites, values, None).map_err(|errors| Refused::joined("decay sites and values pair", errors))),
                    space,
                }
            },
            |decay| match decay.fitting {
                Fitting::Joint => least_squares(&Exponential, &decay.observations, &decay.space, decay.starts.as_view(), Options { .. }, (None, None)),
                Fitting::VariableProjection => separable(&Exponential, &decay.observations, &decay.space, decay.starts.as_view(), Options { .. }, (None, None)),
            },
            |_, solved| {
                let solved = solved.as_ref().map_err(|errors| Refused::joined("nonlinear fit converges", errors))?;
                let parameters = &solved.estimate.parameters;
                Refused::equal(parameters.len(), DECAY.len(), "fit returns every exponential parameter")?;
                iter::zip(parameters.iter(), DECAY).try_for_each(|(&actual, exact)| Refused::near(actual, exact, 1.0e-5, "fit recovers the analytic parameters"))?;
                Refused::unless(solved.estimate.residuals.norm() < 1.0e-4 && solved.active.is_empty(), "fit explains the samples off every bound")?;
                Ok(digest(parameters.iter().map(|value| value.to_le_bytes())))
            },
        )
        .pooled()
    });
    let covariances = iproduct!(Sandwich::VARIANTS, SAMPLES).map(|(&sandwich, samples)| {
        Case::new(
            Id::new("covariance", sandwich.into(), Size::new(samples.strict_cast::<u64>(), "samples")),
            Throughput::Elements(samples.strict_cast::<u64>()),
            move || {
                let mut rng = ChaCha8Rng::seed_from_u64(SEED);
                let sites = scattered(&mut rng, samples);
                let noise = match sandwich {
                    Sandwich::Hc3 => sites.column_iter().map(|site| (0.2 + site[0].abs()) * (rng.random::<f64>() - 0.5)).collect::<Vec<_>>(),
                    Sandwich::NeweyWest => iter::repeat_with(|| rng.random::<f64>() - 0.5)
                        .scan(0.0, |previous, shock| {
                            *previous = 0.6_f64.mul_add(*previous, 0.3 * shock);
                            Some(*previous)
                        })
                        .take(samples)
                        .collect(),
                };
                let response = DVector::from_iterator(samples, iter::zip(sites.column_iter(), noise).map(|(site, error)| quadric(site) + error));
                let exponents = total_degree(DIMENSIONS, DEGREE);
                let observations =
                    must(Observations::new(sites.clone(), DMatrix::from_row_slice(1, samples, response.as_slice()), None).map_err(|errors| Refused::joined("noisy sites and responses pair", errors)));
                let (_, estimate) = must(fit(&observations, exponents.clone(), Options { .. }, (None, None)).map_err(|errors| Refused::joined("noisy response fits", errors)));
                Residuals {
                    sandwich,
                    estimate,
                    design: DMatrix::from_fn(sites.ncols(), exponents.ncols(), |sample, term| {
                        iter::zip(exponents.column(term).iter(), sites.column(sample).iter()).map(|(&power, &at)| at.powi(i32::from(power))).product()
                    }),
                    response,
                }
            },
            |residuals| {
                let estimator = match residuals.sandwich {
                    Sandwich::Hc3 => Estimator::Hc3,
                    Sandwich::NeweyWest => Estimator::NeweyWest { lags: LAGS },
                };
                uncertainty(&residuals.estimate, estimator)
            },
            |residuals, uncertainties| {
                let covariance = match uncertainties.as_ref().map_err(|errors| Refused::joined("sandwich estimates", errors))? {
                    [uncertainty] => Ok(&uncertainty.covariance),
                    _ => Err(Refused::from("covariance covers one response")),
                }?;
                let (design, (observations, terms)) = (&residuals.design, residuals.design.shape());
                let inverse = design.tr_mul(design).cholesky().or_refuse("design gram is positive definite")?.inverse();
                let errors = &residuals.response - design * (&inverse * design.tr_mul(&residuals.response));
                let meat = match residuals.sandwich {
                    Sandwich::Hc3 => {
                        let scores = DMatrix::from_fn(observations, terms, |row, column| design[(row, column)] * errors[row] / (1.0 - (design.row(row) * &inverse).dot(&design.row(row))));
                        scores.tr_mul(&scores)
                    }
                    Sandwich::NeweyWest => {
                        let scores = DMatrix::from_fn(observations, terms, |row, column| design[(row, column)] * errors[row]);
                        let reach = LAGS.get().min(observations - 1);
                        (1..=reach).fold(scores.tr_mul(&scores), |total, lag| {
                            let cross = scores.rows(lag, observations - lag).tr_mul(&scores.rows(0, observations - lag));
                            total + (&cross + cross.transpose()) * (1.0 - lag as f64 / (reach + 1) as f64)
                        }) * (observations as f64 / (observations - terms) as f64)
                    }
                };
                let expected = &inverse * meat * &inverse;
                Refused::unless(covariance.shape() == expected.shape(), "covariance spans every parameter")?;
                let scale = expected.amax();
                iter::zip(covariance.iter(), expected.iter()).try_for_each(|(&actual, &exact)| Refused::near(actual, exact, 1.0e-6 * scale, "covariance matches the closed-form sandwich"))?;
                Ok(digest(covariance.iter().map(|value| value.to_le_bytes())))
            },
        )
        .concurrent()
    });
    polynomials.chain(nonlinear).chain(covariances)
}
