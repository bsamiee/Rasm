use core::iter;
use core::num::FpCategory;

use nalgebra::DMatrixView;
use ordered_float::OrderedFloat;
use rayon::iter::ParallelIterator as _;
use rayon::slice::ParallelSliceMut as _;

use crate::{Input, OptimizeError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Rank {
    pub point: usize,
    pub front: usize,
    pub violation: f64,
    pub crowding: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn rank(objectives: DMatrixView<'_, f64>, constraints: Option<DMatrixView<'_, f64>>) -> Result<Vec<Rank>, OptimizeError> {
    let points = objectives.ncols();
    constraints.map(|constraints| Input::Constraints.extent(points, constraints.ncols())).transpose()?;
    let minimize = |point| objectives.column(point).into_iter().copied().map(OrderedFloat);
    let mut population = Vec::from_fn(points, |point| {
        let violation = constraints.map_or_default(|constraints| constraints.column(point).iter().map(|value| f128::from(value.clamp(0.0, f64::INFINITY))).sum::<f128>());
        (point, match violation {
            value if value.is_nan() => f128::NAN.copysign(1.0),
            value => value,
        })
    });
    population.par_sort_unstable_by(|&(left, violation), &(right, against)| {
        violation.partial_cmp(&against).unwrap_or_else(|| violation.total_cmp(&against)).then_with(|| minimize(left).cmp(minimize(right))).then(left.cmp(&right))
    });
    let (feasible, infeasible) = population.split_at(population.partition_point(|&(_, violation)| violation.classify() == FpCategory::Zero));

    let mut fronts = Vec::<Vec<&(usize, f128)>>::new();
    let dominates = |left, right| iter::zip(minimize(left).skip(1), minimize(right).skip(1)).all(|(value, against)| value <= against);
    let precedes = |front: &[&(usize, f128)], point| match objectives.nrows() {
        2 => front.last().is_some_and(|&&(last, _)| OrderedFloat(objectives[(1, last)]) <= OrderedFloat(objectives[(1, point)])),
        _ => front.iter().rev().any(|&&(other, _)| dominates(other, point)),
    };
    feasible.chunk_by(|&(left, _), &(right, _)| minimize(left).eq(minimize(right))).for_each(|members| {
        let index = match objectives.nrows() {
            0 | 1 => fronts.len(),
            _ => fronts.partition_point(|front| precedes(front, members[0].0)),
        };
        match fronts.get_mut(index) {
            Some(front) => front.extend(members),
            None => fronts.push(members.iter().collect()),
        }
    });
    let violations = infeasible.chunk_by(|&(_, left), &(_, right)| left.total_cmp(&right).is_eq());
    let violated = iter::zip(fronts.len().., violations).flat_map(|(front, members)| iter::repeat(front).zip(members));
    let ordered = fronts.into_iter().enumerate().flat_map(|(front, members)| iter::repeat(front).zip(members));
    let mut ranks = Vec::with_capacity(points);
    ranks.extend(ordered.chain(violated).map(|(front, &(point, violation))| Rank { point, front, violation: violation.cast(), crowding: 0.0 }));

    ranks.par_chunk_by_mut(|left, right| left.front == right.front).for_each_init(Vec::new, |sorted, front| crowding(objectives, front, sorted));
    Ok(ranks)
}

fn crowding(objectives: DMatrixView<'_, f64>, ranks: &mut [Rank], sorted: &mut Vec<(usize, f64)>) {
    objectives.row_iter().for_each(|row| {
        sorted.clear();
        sorted.extend(ranks.iter().enumerate().map(|(slot, rank)| (slot, row[rank.point])).filter(|&(_, value)| !value.is_nan()));
        sorted.sort_unstable_by(|&(left, value), &(right, against)| value.total_cmp(&against).then_with(|| left.cmp(&right)));
        let mut finite = sorted.iter().map(|&(_, value)| value).filter(|value| value.is_finite());
        let span = finite.next().zip(finite.next_back()).filter(|(low, high)| low < high).map(|(low, high)| match high - low {
            span if span.is_finite() => (1.0, span),
            _ => (0.5, f64::midpoint(high, -low)),
        });
        let gaps = iter::once(f64::INFINITY)
            .chain(sorted.array_windows().map(|&[(_, before), _, (_, after)]| span.filter(|_| before < after).map_or_default(|(scale, span)| before.mul_add(-scale, after * scale) / span)))
            .chain(iter::once(f64::INFINITY));
        iter::zip(&*sorted, gaps).for_each(|(&(slot, _), gap)| ranks[slot].crowding += gap);
    });
    ranks.sort_by(|left, right| right.crowding.total_cmp(&left.crowding));
}
