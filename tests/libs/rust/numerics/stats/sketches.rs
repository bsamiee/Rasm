use approx::assert_abs_diff_eq;
use average::Variance;
use datasketches::tdigest::TDigest;
use proptest::property_test;
use rasm_stats::Summary;
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[property_test]
fn shard_merge_and_serialization_preserve_exact_moments_and_counts(#[strategy = proptest::collection::vec(-1000_i16..1000, 2..100)] observations: Vec<i16>) {
    let values = observations.iter().copied().map(f64::from).collect::<Vec<_>>();
    let count = values.len() as f64;
    let mean = values.iter().sum::<f64>() / count;
    let variance = values.iter().map(|value| (value - mean).powi(2)).sum::<f64>() / (count - 1.0);
    let shards = values.chunks(7).map(|chunk| chunk.iter().copied().chain([f64::NAN, f64::INFINITY]).collect::<Summary>()).collect::<Vec<_>>();
    let skipped = (shards.len() * 2).strict_cast::<u64>();
    let forward = shards.iter().cloned().collect::<Summary>();
    let reverse = shards.iter().rev().cloned().collect::<Summary>();
    let parallel = shards.par_iter().cloned().collect::<Summary>();
    let encoded = serde_json::to_string(&forward)?;
    let mut input = serde_json::Deserializer::from_str(&encoded);
    let restored: Summary = serde_path_to_error::deserialize(&mut input)?;
    input.end()?;
    [forward, reverse, parallel, restored].into_iter().try_for_each(|merged| {
        let moments: &Variance = merged.as_ref();
        proptest::prop_assert_eq!(moments.len(), values.len().strict_cast::<u64>());
        proptest::prop_assert_eq!(merged.non_finite(), skipped);
        proptest::prop_assert!((moments.mean() - mean).abs() < 1.0e-8, "mean {} expected {}", moments.mean(), mean);
        proptest::prop_assert!((moments.sample_variance() - variance).abs() < 1.0e-7, "variance {} expected {}", moments.sample_variance(), variance);
        let digest = TDigest::from(merged);
        proptest::prop_assert_eq!(digest.total_weight(), values.len().strict_cast::<u64>());
        proptest::prop_assert_eq!(digest.min_value(), values.iter().copied().min_by(f64::total_cmp));
        proptest::prop_assert_eq!(digest.max_value(), values.iter().copied().max_by(f64::total_cmp));
        Ok(())
    })?;
}

#[test]
fn merged_custom_compression_retains_resolution_and_quantiles() -> Result<(), Failure> {
    let shards = (0..8)
        .map(|block| {
            let mut summary = Summary::new(400)?;
            summary.extend((block * 500..(block + 1) * 500).map(f64::from));
            Ok::<_, Failure>(summary)
        })
        .collect::<Result<Vec<_>, _>>()?;
    let merged = TDigest::from(shards.into_iter().collect::<Summary>());
    assert_eq!(merged.k(), 400, "equal custom compression must not be reduced by collection");
    [0.1, 0.5, 0.9].into_iter().try_for_each(|rank| -> Result<(), Failure> {
        let quantile = merged.quantile(rank)?.ok_or(Failure::Missing(Missing::Quantile))?;
        assert_abs_diff_eq!(quantile, rank * 3999.0, epsilon = 5.0);
        Ok(())
    })?;
    Ok(())
}
