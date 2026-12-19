use core::iter;

use nalgebra::DMatrixView;
use ordered_float::OrderedFloat;
use rayon::iter::{IndexedParallelIterator as _, IntoParallelIterator as _, ParallelIterator as _};
use rayon::slice::ParallelSliceMut as _;

use crate::{Input, OptimizeError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Rank {
    pub point: usize,
    pub front: usize,
    pub violation: f64,
    pub crowding: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn rank(objectives: DMatrixView<'_, f64>, constraints: Option<DMatrixView<'_, f64>>) -> Result<Vec<Rank>, OptimizeError> {
    fn crowding(objectives: DMatrixView<'_, f64>, members: &[(usize, f64)], front: usize) -> Vec<Rank> {
        let mut ranks = members.iter().map(|&(point, violation)| Rank { point, front, violation, crowding: 0.0 }).collect::<Vec<_>>();
        let mut sorted = Vec::with_capacity(ranks.len());
        objectives.row_iter().for_each(|row| {
            sorted.clear();
            sorted.extend(ranks.iter().enumerate().map(|(slot, rank)| (slot, row[rank.point])).filter(|&(_, value)| !value.is_nan()));
            sorted.sort_unstable_by(|&(left, value), &(right, against)| value.total_cmp(&against).then_with(|| left.cmp(&right)));
            let mut finite = sorted.iter().map(|&(_, value)| value).filter(|value| value.is_finite());
            let span = finite.next().zip(finite.next_back()).filter(|(low, high)| low < high).map(|(low, high)| {
                let scale = if (high - low).is_finite() { 1.0 } else { 0.5 };
                (scale, low.mul_add(-scale, high * scale))
            });
            let gaps = iter::once(f64::INFINITY)
                .chain(sorted.array_windows().map(|&[(_, before), _, (_, after)]| span.filter(|_| before < after).map_or_default(|(scale, span)| before.mul_add(-scale, after * scale) / span)))
                .chain(iter::once(f64::INFINITY));
            iter::zip(&sorted, gaps).for_each(|(&(slot, _), gap)| ranks[slot].crowding += gap);
        });
        ranks.sort_by(|left, right| right.crowding.total_cmp(&left.crowding));
        ranks
    }

    let points = objectives.ncols();
    constraints.map(|constraints| Input::Constraints.extent(points, constraints.ncols())).transpose()?;
    let objective = |point: usize| objectives.column(point).into_iter().copied().map(OrderedFloat);
    let dominates = |left, right| iter::zip(objective(left), objective(right)).all(|(left, right)| left <= right);
    let precedes = |front: &[(usize, f64)], point| match objectives.nrows() {
        0 | 1 => true,
        2 => front.last().is_some_and(|&(other, _)| OrderedFloat(objectives[(1, other)]) <= OrderedFloat(objectives[(1, point)])),
        _ => front.iter().rev().any(|&(other, _)| dominates(other, point)),
    };
    let mut population = Vec::from_fn(points, |point| (point, constraints.map_or_default(|constraints| constraints.column(point).iter().map(|value| value.clamp(0.0, f64::INFINITY)).sum::<f64>())));
    population.par_sort_by(|&(left, violation), &(right, against)| OrderedFloat(violation).cmp(&OrderedFloat(against)).then_with(|| objective(left).cmp(objective(right))));
    let (feasible, infeasible) = population.split_at(population.partition_point(|&(_, violation)| violation == 0.0));
    let mut fronts = Vec::<Vec<(usize, f64)>>::new();
    feasible.chunk_by(|&(left, _), &(right, _)| objective(left).eq(objective(right))).for_each(|members| {
        let point = members[0].0;
        let index = fronts.partition_point(|front| precedes(front, point));
        match fronts.get_mut(index) {
            Some(front) => front.extend_from_slice(members),
            None => fronts.push(members.to_vec()),
        }
    });
    Ok(fronts
        .iter()
        .map(Vec::as_slice)
        .chain(infeasible.chunk_by(|&(_, left), &(_, right)| OrderedFloat(left) == OrderedFloat(right)))
        .collect::<Vec<_>>()
        .into_par_iter()
        .enumerate()
        .flat_map_iter(|(front, members)| crowding(objectives, members, front))
        .collect())
}
