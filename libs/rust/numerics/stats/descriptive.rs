use core::iter;

use average::Covariance;
use itertools::Itertools as _;
use nalgebra::{DMatrix, DMatrixView};
use rayon::iter::{IndexedParallelIterator as _, IntoParallelIterator as _, ParallelIterator as _};
use statrs::statistics::{Data, OrderStatistics as _, RankTieBreaker, Statistics};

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
    fn observation(rows: &mut [(f64, usize)], rank: u128) -> f64 {
        let (before, pivot, after) = rows.select_nth_unstable_by(rows.len() / 2, |left, right| left.0.total_cmp(&right.0));
        let start = before.iter().map(|&(_, count)| count.strict_cast::<u128>()).sum::<u128>();
        let end = start + pivot.1.strict_cast::<u128>();
        match rank {
            rank if rank < start => observation(before, rank),
            rank if rank < end => pivot.0,
            _ => observation(after, rank - end),
        }
    }

    (0.0..=1.0).contains(&probability).then_some(())?;
    let mut frequencies = frequencies.into_iter().filter(|&(_, count)| count != 0).peekable();
    let singles = frequencies.peeking_take_while(|&(_, count)| count == 1).map(|(value, _)| value).collect::<Vec<_>>();
    let estimate = if frequencies.peek().is_none() {
        Data::new(singles).quantile(probability)
    } else {
        let mut rows = iter::chain(singles.into_iter().map(|value| (value, 1)), frequencies).collect::<Vec<_>>();
        let count = rows.iter().map(|&(_, count)| count.strict_cast::<u128>()).sum::<u128>();
        let scaled = (count as f64 + 1.0 / 3.0) * probability;
        let position = scaled + 1.0 / 3.0;
        let rank = match probability {
            1.0 => count,
            _ => position.to_int_saturating::<u128>(),
        };
        match rank {
            0 => Statistics::min(rows.iter().map(|&(value, _)| value)),
            rank if rank >= count => Statistics::max(rows.iter().map(|&(value, _)| value)),
            1 => {
                let lower = Statistics::min(rows.iter().map(|&(value, _)| value));
                let offset = position.fract() * (observation(&mut rows, 1) - lower);
                lower + offset
            }
            rank => {
                let lower = observation(&mut rows, rank - 1);
                let offset = position.fract() * (observation(&mut rows, rank) - lower);
                lower + offset
            }
        }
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
    symmetric(&variables, |(left, left_ranks), (right, right_ranks)| {
        let complete = || iter::zip(left.iter().copied(), right.iter().copied()).filter(|(x, y)| x.is_finite() && y.is_finite());
        let moments = match (measure, left_ranks, right_ranks) {
            (Dependence::Covariance | Dependence::Pearson, ..) => complete().collect::<Covariance>(),
            (Dependence::Spearman, Some(x), Some(y)) => iter::zip(x.iter().copied(), y.iter().copied()).collect(),
            (Dependence::Spearman, ..) => {
                let (x, y): (Vec<f64>, Vec<f64>) = complete().unzip();
                iter::zip(ranked(x), ranked(y)).collect()
            }
        };
        match measure {
            Dependence::Covariance => moments.sample_covariance(),
            Dependence::Pearson | Dependence::Spearman => moments.pearson().clamp(-1.0, 1.0),
        }
    })
}

// --- [MATRICES]

#[must_use]
pub(crate) fn symmetric<T, F>(items: &[T], entry: F) -> DMatrix<f64>
where
    T: Sync,
    F: Fn(&T, &T) -> f64 + Sync,
{
    let mut matrix = DMatrix::<f64>::zeros(items.len(), items.len());
    matrix.par_column_iter_mut().zip(items).enumerate().for_each(|(column, (mut entries, right))| iter::zip(entries.iter_mut(), &items[..=column]).for_each(|(slot, left)| *slot = entry(left, right)));
    matrix.fill_lower_triangle_with_upper_triangle();
    matrix
}
