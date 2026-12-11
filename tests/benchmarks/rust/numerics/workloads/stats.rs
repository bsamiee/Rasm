use core::iter;
use core::range::RangeInclusive;

use average::{Merge as _, Variance};
use datasketches::tdigest::TDigest;
use nalgebra::DMatrix;
use nonempty_collections::nebtm;
use rasm_bench::{digest_chunks, must};
use rasm_stats::{Bounds, Indices, Saltelli, StatsError, Summary, Window, fit};
use rayon::iter::{IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};

use super::{Case, Failure};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    fn quantiles(count: u32) -> Case {
        const RANKS: [f64; 7] = [0.001, 0.01, 0.1, 0.5, 0.9, 0.99, 0.999];
        let shard_size = count / 8;
        let values = (0..8)
            .flat_map(|shard| {
                (0..shard_size).map(move |index| {
                    let rank = shard * shard_size + (index * 9973).rem_euclid(shard_size);
                    (10.0 * f64::from(rank) / f64::from(count)).exp()
                })
            })
            .collect::<Vec<_>>();
        let shards = values.chunks_exact(must(usize::try_from(shard_size))).map(|chunk| chunk.iter().copied().chain([f64::NAN, f64::INFINITY]).collect::<Vec<_>>()).collect::<Vec<_>>();
        let mean = values.iter().sum::<f64>() / f64::from(count);
        let variance = values.iter().map(|value| (value - mean).powi(2)).sum::<f64>() / f64::from(count - 1);
        let mut ordered = values;
        ordered.sort_unstable_by(f64::total_cmp);
        Case::new(
            format!("tdigest/{count}-samples-8-shards"),
            u64::from(count) + 16,
            (shards, ordered),
            |(shards, _)| {
                let summaries = shards
                    .par_iter()
                    .map(|shard| {
                        let mut summary = Summary::new(400)?;
                        summary.extend(shard.iter().copied());
                        Ok(summary)
                    })
                    .collect::<Result<Vec<_>, StatsError>>()?;
                let summary = summaries.into_iter().collect::<Summary>();
                let moments: &Variance = summary.as_ref();
                let measures = (moments.len(), moments.mean(), moments.sample_variance(), summary.non_finite());
                let digest = TDigest::from(summary);
                let estimates = digest.quantiles(&RANKS)?.ok_or(Failure::MissingQuantiles)?;
                Ok((measures, digest, estimates))
            },
            move |(_, ordered), ((length, observed_mean, observed_variance, skipped), digest, estimates)| {
                assert!(*length == u64::from(count) && digest.total_weight() == *length && *skipped == 16, "t-digest finite and skipped counts");
                assert!(digest.k() == 400 && estimates.len() == RANKS.len(), "t-digest compression or quantile count");
                assert!(
                    digest.min_value().map(f64::to_bits) == ordered.first().copied().map(f64::to_bits) && digest.max_value().map(f64::to_bits) == ordered.last().copied().map(f64::to_bits),
                    "t-digest extrema"
                );
                assert!((*observed_mean - mean).abs() <= mean * 1.0e-10 && (*observed_variance - variance).abs() <= variance * 1.0e-10, "t-digest exact moments");
                for (estimate, rank) in iter::zip(estimates, RANKS) {
                    let empirical = nalgebra::convert::<usize, f64>(ordered.partition_point(|value| value <= estimate)) / f64::from(count);
                    assert!(estimate.is_finite() && (empirical - rank).abs() <= 0.003, "t-digest empirical quantile rank");
                }
                Ok(digest_chunks(estimates.iter().copied().chain([*observed_mean, *observed_variance]).map(f64::to_le_bytes)))
            },
        )
    }
    fn calibration(count: u32) -> Case {
        let pairs = (0..count)
            .map(|hour| {
                let measured = 30.0_f64.mul_add((f64::from(hour.rem_euclid(24)) * core::f64::consts::TAU / 24.0).sin(), 120.0);
                let residual = if hour.is_multiple_of(2) { 1.0 } else { 7.0 };
                (measured, measured - residual)
            })
            .chain([(f64::NAN, 1.0), (120.0, f64::INFINITY)])
            .collect::<Vec<_>>();
        let correction = f64::from(count) / f64::from(count - 4);
        Case::new(
            format!("calibration/fit/{count}-observations"),
            u64::from(count) + 2,
            pairs,
            |pairs| Ok(fit(pairs.iter().copied(), 4)?),
            move |_, result| {
                assert!(result.non_finite == 2, "calibration skipped observation count");
                assert!((result.nmbe - correction * 4.0 / 120.0).abs() < 1.0e-10, "calibration analytical NMBE");
                assert!((result.cv_rmse - correction.sqrt() * 5.0 / 120.0).abs() < 1.0e-10, "calibration analytical CV-RMSE");
                Ok(digest_chunks([result.nmbe, result.cv_rmse].into_iter().map(f64::to_le_bytes)))
            },
        )
    }
    [(10_000, 1), (50_000, 4)]
        .into_iter()
        .map(|(samples, batches)| sensitivity(samples, batches))
        .chain([10_000, 200_000].into_iter().map(quantiles))
        .chain([8760, 175_200].into_iter().map(calibration))
}

// --- [SENSITIVITY]

fn sensitivity(batch_size: u16, batch_count: u32) -> Case {
    const RESPONSES: [(f64, [f64; 3], [f64; 3]); 4] = [
        (14.0 / 3.0, [1.0 / 14.0, 4.0 / 14.0, 9.0 / 14.0], [1.0 / 14.0, 4.0 / 14.0, 9.0 / 14.0]),
        (1.0 / 9.0, [0.0; 3], [1.0, 1.0, 0.0]),
        (31.0 / 9.0, [27.0 / 31.0, 0.0, 0.0], [27.0 / 31.0, 4.0 / 31.0, 4.0 / 31.0]),
        (19.0 / 45.0, [4.0 / 19.0, 15.0 / 19.0, 0.0], [4.0 / 19.0, 15.0 / 19.0, 0.0]),
    ];
    fn merge_sensitivity(held: &mut [(u64, Vec<Indices>)], observed: Vec<(u64, Vec<Indices>)>) {
        for ((skipped, dimensions), (other_skipped, other_dimensions)) in iter::zip(held, observed) {
            *skipped += other_skipped;
            for (Indices { first, total, variance }, other) in iter::zip(dimensions, other_dimensions) {
                first.merge(&other.first);
                total.merge(&other.total);
                variance.merge(&other.variance);
            }
        }
    }
    let count = u64::from(batch_size) * u64::from(batch_count);
    let bounds = must(Bounds::try_new(RangeInclusive { start: -1.0, last: 1.0 }));
    let space = nebtm!["x" => bounds, "y" => bounds, "z" => bounds];
    let window = must(Window::try_new(RangeInclusive { start: 0, last: batch_size - 1 }));
    Case::new(
        format!("saltelli/{count}-samples"),
        count,
        (space, window),
        move |(space, window)| {
            let batches = (0..batch_count)
                .into_par_iter()
                .map(|batch| {
                    let design = Saltelli::new(space, *window, 2024 + batch);
                    let points = design.as_ref();
                    let outputs = DMatrix::from_iterator(
                        RESPONSES.len(),
                        points.ncols(),
                        points.column_iter().flat_map(|point| {
                            let (x, y, z) = (point[0], point[1], point[2]);
                            [3.0_f64.mul_add(z, 2.0_f64.mul_add(y, x)), x * y, 3.0_f64.mul_add(x, 2.0 * y * z), x.mul_add(x, y)]
                        }),
                    );
                    design
                        .indices(outputs.as_view())?
                        .into_iter()
                        .map(|result| result.map(|result| (result.non_finite, result.dimensions.into_iter().map(|(_, indices)| indices).collect::<Vec<_>>())))
                        .collect::<Result<Vec<_>, StatsError>>()
                })
                .collect::<Result<Vec<_>, StatsError>>()?;
            let mut batches = batches.into_iter();
            let mut aggregate = batches.next().ok_or(Failure::MissingSaltelliBatch)?;
            for batch in batches {
                merge_sensitivity(&mut aggregate, batch);
            }
            Ok(aggregate)
        },
        move |_, outputs| {
            assert!(outputs.len() == RESPONSES.len(), "Saltelli response count");
            for ((skipped, dimensions), (variance, first_order, total_order)) in iter::zip(outputs, RESPONSES) {
                assert!(*skipped == 0 && dimensions.len() == 3, "Saltelli dimension count or discarded rows");
                for (indices, (first, total)) in iter::zip(dimensions, iter::zip(first_order, total_order)) {
                    assert!(indices.first.len() == count && indices.total.len() == count && indices.variance.len() == 2 * count, "Saltelli sample count");
                    let observed = indices.variance.population_variance();
                    assert!((observed - variance).abs() <= variance * 0.03, "Saltelli analytic variance");
                    assert!((indices.first.population_covariance() / observed - first).abs() <= 0.025, "Saltelli analytic first-order sensitivity");
                    assert!((indices.total.mean() / observed - total).abs() <= 0.025, "Saltelli analytic total-order sensitivity");
                }
            }
            Ok(digest_chunks(
                outputs
                    .iter()
                    .flat_map(|(_, dimensions)| {
                        dimensions.iter().flat_map(|indices| {
                            let variance = indices.variance.population_variance();
                            [variance, indices.first.population_covariance() / variance, indices.total.mean() / variance]
                        })
                    })
                    .map(f64::to_le_bytes),
            ))
        },
    )
}
