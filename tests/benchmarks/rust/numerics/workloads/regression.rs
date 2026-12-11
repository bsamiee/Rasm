use core::range::RangeInclusive;

use nalgebra::{DMatrix, DVector, DVectorView, convert};
use nonempty_collections::{NEBTreeMap, nebtm};
use num_dual::DualNum;
use rasm_bench::{SeededRng, digest_chunks, must};
use rasm_numerical_analysis::Observations;
use rasm_regression::{Estimator, Loss, Model, Options, Separable, evaluate, fit, least_squares, separable, total_degree, uncertainty};
use rasm_stats::Bounds;
use typed_floats::tf64::StrictlyPositiveFinite;

use super::{Case, Failure, must_many};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Regime {
    Weighted,
    Contaminated,
    RankDeficient,
}

impl Regime {
    const fn name(self) -> &'static str {
        match self {
            Self::Weighted => "weighted",
            Self::Contaminated => "huber-outliers",
            Self::RankDeficient => "rank-deficient",
        }
    }
}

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

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    fn polynomial_fit(points: usize, regime: Regime) -> Case {
        fn polynomial(x: f64, y: f64, z: f64) -> f64 { (0.25 * z).mul_add(z, (0.4 * x).mul_add(y, 0.1_f64.mul_add(z, 0.8_f64.mul_add(-y, 1.2_f64.mul_add(x, 2.0))))) }
        let mut rng = SeededRng::new(7123);
        let sites = DMatrix::from_fn(3, points, |row, point| match regime {
            Regime::RankDeficient if row == 1 => 2.0 * (convert::<usize, f64>(point) * 0.31).sin(),
            Regime::RankDeficient if row == 0 => (convert::<usize, f64>(point) * 0.31).sin(),
            Regime::Weighted | Regime::Contaminated | Regime::RankDeficient => 2.0_f64.mul_add(rng.next_f64(), -1.0),
        });
        let clean = DMatrix::from_fn(1, points, |_, column| polynomial(sites[(0, column)], sites[(1, column)], sites[(2, column)]));
        let measured = DMatrix::from_fn(1, points, |_, column| {
            clean[(0, column)]
                + match regime {
                    Regime::Contaminated if column % 71 == 0 =>
                        if column % 2 == 0 {
                            15.0
                        } else {
                            -15.0
                        },
                    Regime::Weighted | Regime::Contaminated | Regime::RankDeficient => 0.0,
                }
        });
        let weights = DVector::from_fn(points, |point, _| convert::<usize, f64>(point % 9).mul_add(0.25, 0.5));
        let observations = must_many(Observations::new(sites, measured, Some(weights)));
        let exponents = total_degree(3, 2);
        let options = match regime {
            Regime::Contaminated => Options { loss: Loss::Huber(must(StrictlyPositiveFinite::new(0.05))), .. },
            Regime::Weighted | Regime::RankDeficient => Options { .. },
        };
        Case::new(
            format!("polynomial/{}/{points}", regime.name()),
            must(u64::try_from(points)),
            (observations, exponents, options, clean),
            |(observations, exponents, options, _)| {
                let (fitted, estimate) = fit(observations, exponents.clone(), *options, (None, None)).map_err(Failure::Regression)?;
                let predictions = evaluate(&fitted, observations.sites()).map_err(Failure::Regression)?;
                Ok((estimate, predictions))
            },
            move |(_, exponents, _, clean), (estimate, prediction)| {
                let limit = match regime {
                    Regime::Contaminated => 0.02,
                    Regime::Weighted | Regime::RankDeficient => 1.0e-7,
                };
                let expected_rank = match regime {
                    Regime::RankDeficient => 6,
                    Regime::Weighted | Regime::Contaminated => exponents.ncols(),
                };
                assert!(estimate.rank() == expected_rank, "polynomial design rank differs from the known independent basis");
                assert!(
                    prediction.shape() == clean.shape() && prediction.iter().zip(clean.iter()).all(|(actual, target)| (actual - target).abs() < limit),
                    "polynomial fit differs from uncontaminated analytical response"
                );
                Ok(digest_chunks(prediction.iter().copied().map(f64::to_le_bytes)))
            },
        )
    }
    fn nonlinear(points: usize, starts: usize, profiled: bool) -> Case {
        let x = DMatrix::from_fn(1, points, |_, column| 6.0 * convert::<usize, f64>(column) / convert::<usize, f64>(points - 1));
        let y = x.map(|site| 4.0_f64.mul_add((-0.8 * site).exp(), 2.5));
        let observations = must_many(Observations::new(x, y, None));
        let decay = must(Bounds::try_new(RangeInclusive { start: 0.05, last: 2.0 }));
        let offsets = must(Bounds::try_new(RangeInclusive { start: 0.0, last: 5.0 }));
        let amplitudes = must(Bounds::try_new(RangeInclusive { start: 0.0, last: 8.0 }));
        let space = if profiled { NEBTreeMap::new(0, decay) } else { nebtm![0 => decay, 1 => offsets, 2 => amplitudes] };
        let initials = DMatrix::from_fn(space.len().get(), starts, |row, column| {
            let share = convert::<usize, f64>(column + 1) / convert::<usize, f64>(starts + 1);
            match row {
                0 => 1.8_f64.mul_add(share, 0.1),
                1 => 3.0_f64.mul_add(share, 1.0),
                _ => 5.0_f64.mul_add(share, 1.5),
            }
        });
        let approach = if profiled { "variable-projection" } else { "joint" };
        Case::new(
            format!("nonlinear/{approach}/{points}-{starts}-starts"),
            must(u64::try_from(points * starts)),
            (observations, space, initials),
            move |(observations, space, initials)| {
                let solved = if profiled {
                    separable(&Exponential, observations, space, initials.as_view(), Options { .. }, (None, None))
                } else {
                    least_squares(&Exponential, observations, space, initials.as_view(), Options { .. }, (None, None))
                }
                .map_err(Failure::Regression)?;
                let errors = uncertainty(&solved.estimate, Estimator::Hc3).map_err(Failure::Regression)?;
                Ok((solved, errors))
            },
            |_, (solved, covariance)| {
                let estimate = solved.estimate.parameters();
                assert!(
                    estimate.len() == 3 && estimate.iter().zip([0.8, 2.5, 4.0]).all(|(actual, exact)| (actual - exact).abs() < 1.0e-5),
                    "multistart fit did not recover the analytical exponential parameters"
                );
                assert!(solved.estimate.residuals().norm() < 1.0e-4 && solved.active.is_empty(), "exponential fit has unexplained residuals or artificial active bounds");
                assert!(covariance.len() == 1 && covariance.iter().all(|row| row.covariance.iter().all(|value| value.is_finite())), "HC3 covariance is not finite");
                Ok(digest_chunks(estimate.iter().chain(covariance.iter().flat_map(|row| row.covariance.iter())).copied().map(f64::to_le_bytes)))
            },
        )
    }
    [1024, 20000]
        .into_iter()
        .flat_map(|points| [Regime::Weighted, Regime::Contaminated, Regime::RankDeficient].into_iter().map(move |regime| polynomial_fit(points, regime)))
        .chain([(256, 2), (2048, 8)].into_iter().flat_map(|(points, starts)| [false, true].into_iter().map(move |profiled| nonlinear(points, starts, profiled))))
}
