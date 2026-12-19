use core::iter;

use average::Covariance;
use dashu::rational::Relaxed;
use nalgebra::{DMatrix, DMatrixView};
use num_traits::{FromPrimitive as _, ToPrimitive as _};
use rayon::iter::{IndexedParallelIterator as _, IntoParallelIterator as _, ParallelIterator as _};
use statrs::statistics::{Data, OrderStatistics as _, RankTieBreaker};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Dependence {
    Covariance,
    Pearson,
    Spearman,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [QUANTILES]

#[must_use]
pub fn quantile(frequencies: impl IntoIterator<Item = (f64, usize)>, probability: f64) -> Option<f64> {
    fn adjacent(rows: &mut [(f64, usize)], lower: u128, upper: u128) -> (f64, f64) {
        let (before, pivot, after) = rows.select_nth_unstable_by(rows.len() / 2, |left, right| left.0.total_cmp(&right.0));
        let start = before.iter().map(|&(_, count)| count.strict_cast::<u128>()).sum::<u128>();
        let end = start + pivot.1.strict_cast::<u128>();
        match (lower, upper) {
            (_, upper) if upper < start => adjacent(before, lower, upper),
            (lower, _) if lower >= end => adjacent(after, lower - end, upper - end),
            (lower, _) if lower < start => (before.iter().map(|&(value, _)| value).max_by(f64::total_cmp).unwrap_or(pivot.0), pivot.0),
            (_, upper) if upper >= end => (pivot.0, after.iter().map(|&(value, _)| value).min_by(f64::total_cmp).unwrap_or(pivot.0)),
            _ => (pivot.0, pivot.0),
        }
    }

    (0.0..=1.0).contains(&probability).then_some(())?;
    let mut rows = frequencies.into_iter().filter(|&(_, count)| count != 0).map(|row| (!row.0.is_nan()).then_some(row)).collect::<Option<Vec<_>>>()?;
    let count = rows.iter().map(|&(_, count)| count.strict_cast::<u128>()).sum::<u128>();
    type8(count, probability, |lower, upper| match (lower, upper) {
        (0, 0) => rows.iter().map(|&(value, _)| value).min_by(f64::total_cmp).map(|value| (value, value)),
        (lower, _) if lower + 1 == count => rows.iter().map(|&(value, _)| value).max_by(f64::total_cmp).map(|value| (value, value)),
        _ => Some(adjacent(&mut rows, lower, upper)),
    })
}

pub(crate) fn type8(count: u128, probability: f64, locate: impl FnOnce(u128, u128) -> Option<(f64, f64)>) -> Option<f64> {
    let last = count.checked_sub(1)?;
    let position = (Relaxed::from(3 * count + 1) * Relaxed::from_f64(probability)? + Relaxed::ONE) / Relaxed::from(3);
    let (whole, fraction) = position.split_at_point();
    let rank = whole.to_u128()?;
    let lower_rank = rank.saturating_sub(1).min(last);
    let upper_rank = match &fraction {
        fraction if fraction.is_zero() => lower_rank,
        _ => rank.min(last),
    };
    let (lower, upper) = locate(lower_rank, upper_rank)?;
    let estimate = match (lower, upper) {
        (lower, upper) if lower.to_bits() == upper.to_bits() => lower,
        (lower, upper) => Relaxed::from_f64(lower).zip(Relaxed::from_f64(upper)).map_or(lower + upper, |(low, high)| ((high - &low) * fraction + low).to_f64().value()),
    };
    (!estimate.is_nan()).then_some(estimate)
}

// --- [DEPENDENCE]

#[must_use]
pub fn dependence(points: DMatrixView<'_, f64>, measure: Dependence) -> DMatrix<f64> {
    let ranked = |values: Vec<f64>| Data::new(values).ranks(RankTieBreaker::Average);
    let variables = (0..points.nrows())
        .into_par_iter()
        .map(|variable| {
            let row = points.row(variable);
            let ranks = (measure == Dependence::Spearman && row.iter().all(|value| value.is_finite())).then(|| ranked(row.iter().copied().collect()));
            (row, ranks)
        })
        .collect::<Vec<_>>();
    let divisor = |scale| match scale {
        0.0 => 1.0,
        positive => positive,
    };
    let covariance = Covariance::sample_covariance;
    let correlation = |moments: &Covariance| covariance(moments) / moments.sample_variance_x().sqrt() / moments.sample_variance_y().sqrt();
    symmetric(&variables, None, |(left, left_ranks), (right, right_ranks)| {
        let complete = || iter::zip(left.iter().copied(), right.iter().copied()).filter(|(x, y)| x.is_finite() && y.is_finite());
        let rescaled = || {
            let scales = complete().fold([0.0_f64; 2], |[x_scale, y_scale], (x, y)| [x_scale.max(x.abs()), y_scale.max(y.abs())]);
            let [x_divisor, y_divisor] = scales.map(divisor);
            (complete().map(|(x, y)| (x / x_divisor, y / y_divisor)).collect::<Covariance>(), scales)
        };
        let moments = match (measure, left_ranks, right_ranks) {
            (Dependence::Covariance | Dependence::Pearson, ..) => complete().collect::<Covariance>(),
            (Dependence::Spearman, Some(x), Some(y)) => iter::zip(x.iter().copied(), y.iter().copied()).collect(),
            (Dependence::Spearman, ..) => {
                let (x, y): (Vec<f64>, Vec<f64>) = complete().unzip();
                iter::zip(ranked(x), ranked(y)).collect()
            }
        };
        let extreme = moments.len() >= 2 && (!covariance(&moments).is_finite() || !moments.sample_variance_x().is_normal() || !moments.sample_variance_y().is_normal());
        match measure {
            Dependence::Covariance if extreme => {
                let (scaled, [x_scale, y_scale]) = rescaled();
                (covariance(&scaled).cast::<f128>() * x_scale.cast::<f128>() * y_scale.cast::<f128>()).cast()
            }
            Dependence::Pearson if extreme => correlation(&rescaled().0).clamp(-1.0, 1.0),
            Dependence::Covariance => covariance(&moments),
            Dependence::Pearson | Dependence::Spearman => correlation(&moments).clamp(-1.0, 1.0),
        }
    })
}

// --- [MATRICES]

#[must_use]
pub(crate) fn symmetric<T, F>(items: &[T], constant_diagonal: Option<f64>, entry: F) -> DMatrix<f64>
where
    T: Sync,
    F: Fn(&T, &T) -> f64 + Sync,
{
    let mut matrix = DMatrix::<f64>::zeros(items.len(), items.len());
    matrix.par_column_iter_mut().zip(items).enumerate().for_each(|(column, (mut entries, right))| {
        iter::zip(entries.iter_mut(), &items[..column]).for_each(|(slot, left)| *slot = entry(left, right));
        entries[column] = constant_diagonal.unwrap_or_else(|| entry(right, right));
    });
    matrix.fill_lower_triangle_with_upper_triangle();
    matrix
}
