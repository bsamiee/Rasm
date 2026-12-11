use core::f64::consts::PI;
use core::num::NonZero;
use core::range::RangeInclusive;

use nalgebra::{DMatrix, DVector, convert};
use nonempty_collections::nev;
use rasm_bench::{digest_chunks, must};
use rasm_numerical_analysis::{Domain, Extrapolation, Kernel, Method, Observations, Reading, Settings, curve, evaluate, integrate, krige, predict, roots};
use rasm_stats::Bounds;
use typed_floats::tf64::StrictlyPositiveFinite;

use super::{Case, Failure, must_many};

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    fn spline(points: usize) -> Case {
        let x = DMatrix::from_fn(1, points, |_, column| convert::<usize, f64>(column) / convert::<usize, f64>(points - 1));
        let measured = x.map(f64::exp);
        let observations = must_many(Observations::new(x, measured, None));
        let queries = DMatrix::from_fn(1, points - 1, |_, column| (convert::<usize, f64>(column) + 0.5) / convert::<usize, f64>(points - 1));
        Case::new(
            format!("spline/monotone/{points}"),
            must(u64::try_from(points)),
            (observations, queries),
            |(observations, queries)| {
                let fitted = curve(observations, Method::Monotone, None, (None, None)).map_err(Failure::Analysis)?;
                evaluate(&fitted, queries.as_view(), &[Reading::Value], Extrapolation::Refuse).map_err(Failure::Analysis)
            },
            |(_, queries), values| {
                assert!(values.len() == queries.ncols(), "spline omitted query values");
                assert!(values.iter().zip(queries.iter()).all(|(value, site)| (value - site.exp()).abs() < 1.0e-6), "monotone interpolation differs from exponential reference");
                Ok(digest_chunks(values.iter().copied().map(f64::to_le_bytes)))
            },
        )
    }
    fn brackets(count: usize) -> Case {
        let interval = must(Bounds::try_new(RangeInclusive { start: 0.1, last: (convert::<usize, f64>(count) + 0.5) * PI }));
        let steps = must(NonZero::new(count * 16).ok_or("empty root search"));
        let tolerance = must(StrictlyPositiveFinite::new(1.0e-10));
        Case::new(
            format!("roots/oscillatory/{count}"),
            must(u64::try_from(steps.get())),
            (interval, steps, tolerance),
            |(interval, steps, tolerance)| roots::bracketed(f64::sin, *interval, *steps, Some(*tolerance), (None, None)).map_err(Failure::Analysis),
            move |_, values| {
                assert!(values.len() == count, "root count differs from the known sinusoidal zeros");
                assert!(values.iter().enumerate().all(|(index, root)| (root - convert::<usize, f64>(index + 1) * PI).abs() < 1.0e-7), "bracket search returned inaccurate or unordered roots");
                Ok(digest_chunks(values.iter().copied().map(f64::to_le_bytes)))
            },
        )
    }
    fn quadrature(components: usize) -> Case {
        let interval = must(Bounds::try_new(RangeInclusive { start: 0.0, last: 1.0 }));
        let frequencies = (1..=components).map(|index| 0.25 + 4.0 * convert::<usize, f64>(index) / convert::<usize, f64>(components)).collect::<Vec<_>>();
        let settings = Settings { absolute: Some(must(StrictlyPositiveFinite::new(1.0e-9))), .. };
        Case::new(
            format!("quadrature/exponential-cosine/{components}"),
            must(u64::try_from(components)),
            ([Domain::Box(nev![interval, interval])], frequencies, settings),
            |(domain, frequencies, settings)| {
                integrate(
                    |site| DVector::from_iterator(frequencies.len(), frequencies.iter().map(|frequency| (-frequency * site[0]).exp() * (frequency * site[1]).cos())),
                    domain.clone(),
                    *settings,
                    |value: &f64| value.abs(),
                )
                .map_err(Failure::Analysis)
            },
            |(_, frequencies, _), integral| {
                assert!(integral.estimate.len() == frequencies.len() && integral.evaluations > 0, "quadrature returned no component estimates");
                assert!(
                    integral.estimate.iter().zip(frequencies).all(|(actual, &frequency)| {
                        let exact = -(-frequency).exp_m1() * frequency.sin() / frequency.powi(2);
                        (actual - exact).abs() < 1.0e-8
                    }),
                    "quadrature differs from analytic separable integral"
                );
                Ok(digest_chunks(integral.estimate.iter().copied().map(f64::to_le_bytes)))
            },
        )
    }
    fn gaussian(points: usize) -> Case {
        fn radial_field(x: f64, y: f64, centers: [[f64; 2]; 2], length: f64) -> f64 {
            let [first, second] = centers.map(|[cx, cy]| (-0.5 * (x - cx).mul_add(x - cx, (y - cy).powi(2)) / length.powi(2)).exp());
            2.3 + first - second
        }
        let side = points.isqrt() + 1;
        let sites = DMatrix::from_fn(2, points, |row, point| {
            let lattice = convert::<usize, f64>(if row == 0 { point % side } else { point / side });
            0.12_f64.mul_add((convert::<usize, f64>(point * (row + 3)) * 0.73).sin(), lattice)
        });
        let centers = [points / 3, points * 2 / 3].map(|point| [sites[(0, point)], sites[(1, point)]]);
        let length = 0.6;
        let values = DMatrix::from_fn(1, points, |_, point| radial_field(sites[(0, point)], sites[(1, point)], centers, length));
        let observations = must_many(Observations::new(sites, values, None));
        let queries = DMatrix::from_fn(2, 256, |row, point| {
            let center = centers[point % 2][row];
            1.1_f64.mul_add((convert::<usize, f64>(point * (row + 5)) * 0.79).sin(), center)
        });
        let lengths = [must(StrictlyPositiveFinite::new(length)); 2];
        let variance = must(StrictlyPositiveFinite::new(1.0));
        Case::new(
            format!("scattered/gaussian-kernel-fit-predict/{points}"),
            must(u64::try_from(points)),
            (observations, queries, lengths, variance),
            |(observations, queries, lengths, variance)| {
                let model = krige(observations, Kernel::Gaussian, lengths, *variance, None, DMatrix::zeros(2, 1)).map_err(Failure::Analysis)?;
                predict(&model, queries.as_view()).map_err(Failure::Analysis)
            },
            move |(_, queries, _, _), predictions| {
                let [prediction] = predictions else {
                    return Err(Failure::UnexpectedPredictions(predictions.len()));
                };
                assert!(prediction.mean.len() == queries.ncols(), "kriging omitted query values");
                assert!(
                    prediction.mean.iter().zip(queries.column_iter()).all(|(actual, query)| (actual - radial_field(query[0], query[1], centers, length)).abs() < 1.0e-7)
                        && prediction.variance.iter().all(|value| value.is_finite() && *value >= 0.0),
                    "scattered Gaussian interpolation differs from its known radial field"
                );
                Ok(digest_chunks(prediction.mean.iter().chain(prediction.variance.iter()).copied().map(f64::to_le_bytes)))
            },
        )
    }
    [1024, 16384].into_iter().map(spline).chain([100, 2000].into_iter().map(brackets)).chain([4, 32].into_iter().map(quadrature)).chain([200, 5000].into_iter().map(gaussian))
}
