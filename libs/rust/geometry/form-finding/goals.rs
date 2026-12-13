use core::{convert, iter};
use std::collections::BTreeMap;

use faer::linalg::solvers::Solve as _;
use faer::sparse::linalg::matmul::sparse_dense_matmul;
use faer::sparse::{SparseColMat, Triplet};
use faer::{Accum, MatMut, MatRef, get_global_parallelism};
use itertools::Itertools as _;
use nalgebra::{DMatrixView, DVector, Isometry3, Point3, Unit, Vector3};
use nonempty_collections::{IntoNonEmptyIterator as _, NEBTreeMap, NEVec, NonEmptyIterator as _};
use rasm_optimization::{Settings, Solution, Target, optimize};
use rasm_stats::Bounds;
use rayon::iter::{Either, ParallelIterator as _};
use validated::Validated;

use crate::densities::{Solved, solved};
use crate::{Form, FormError, Input, Network, balance, form, vector};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Measure {
    Position { node: usize, target: Point3<f64> },
    Plane { node: usize, plane: Isometry3<f64> },
    Length { edge: usize, target: f64 },
    Force { edge: usize, target: f64 },
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Goal {
    pub weight: f64,
    pub measure: Measure,
}

#[derive(Debug, Clone)]
pub struct Optimum {
    pub solution: Solution,
    pub form: Form,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn optima<K>(
    network: &Network,
    goals: &[Goal],
    space: &NEBTreeMap<K, Bounds>,
    groups: &[K],
    starts: DMatrixView<'_, f64>,
    settings: &Settings<'_>,
) -> Result<Vec<Result<Optimum, NEVec<FormError>>>, NEVec<FormError>>
where
    K: Ord + Sync,
{
    let dimensions = space.keys().into_iter().enumerate().map(|(dimension, key)| (key, dimension)).collect::<BTreeMap<_, _>>();
    let refusals = Validated::from((groups.len() == network.edges.len()).ok_or(FormError::Shape { input: Input::Groups, expected: network.edges.len(), found: groups.len() }));
    let memberships = groups
        .iter()
        .enumerate()
        .map(|(edge, key)| dimensions.get(key).map(|&dimension| Triplet::new(edge, dimension, 1.0)).ok_or(FormError::Entry { input: Input::Groups, index: edge }))
        .collect::<Validated<Vec<_>, _>>();
    let rank = |node: usize| network.index.get(node).copied().flatten();
    let resolved = goals
        .iter()
        .enumerate()
        .map(|(index, &goal)| {
            match goal.measure {
                Measure::Position { node, target } => rank(node).filter(|_| target.iter().all(|coordinate| coordinate.is_finite())),
                Measure::Plane { node, plane } => rank(node).filter(|_| plane.to_homogeneous().iter().all(|entry| entry.is_finite())),
                Measure::Length { edge, target } => (edge < network.edges.len() && target.is_finite() && target >= 0.0).then_some(edge),
                Measure::Force { edge, target } => (edge < network.edges.len() && target.is_finite()).then_some(edge),
            }
            .filter(|_| goal.weight.is_finite() && goal.weight > 0.0)
            .map(|column| (column, goal))
            .ok_or(FormError::Entry { input: Input::Goals, index })
        })
        .collect::<Validated<Vec<_>, _>>();
    let (memberships, resolved) = refusals.map3(memberships, resolved, |(), triplets, columns| (triplets, columns)).ok()?;
    let grouping = SparseColMat::<usize, f64>::try_new_from_triplets(network.edges.len(), space.len().get(), &memberships).map_err(FormError::from)?;
    Ok(starts
        .par_column_iter()
        .map(|start| -> Result<Optimum, NEVec<FormError>> {
            let solution = optimize(
                space,
                start.into_owned(),
                Target::Minimize,
                |point: &[f64], slot: Option<&mut [f64]>| -> Result<f64, FormError> {
                    let densities = grouped(&grouping, point);
                    let Solved { factor, spans, free } = solved(network, densities.as_view())?;
                    let edge = |column: usize| Unit::try_new_and_get(vector(spans.row(column)), 0.0).map_or_else(|| (Vector3::zeros(), 0.0), |(direction, length)| (direction.into_inner(), length));
                    let terms = resolved.iter().map(|&(column, Goal { weight, measure })| match measure {
                        Measure::Position { target, .. } => {
                            let residual = vector(free.row(column)) - target.coords;
                            (weight * residual.norm_squared(), Either::Left((column, residual * (2.0 * weight))))
                        }
                        Measure::Plane { plane, .. } => {
                            let residual = plane.inverse_transform_point(&Point3::from(vector(free.row(column)))).z;
                            (weight * residual * residual, Either::Left((column, plane.rotation * Vector3::z() * (2.0 * weight * residual))))
                        }
                        Measure::Length { target, .. } => {
                            let (direction, length) = edge(column);
                            let residual = length - target;
                            (weight * residual * residual, Either::Right((column, direction * (2.0 * weight * residual), 0.0)))
                        }
                        Measure::Force { target, .. } => {
                            let ((direction, length), density) = (edge(column), densities[column]);
                            let residual = density.mul_add(length, -target);
                            (weight * residual * residual, Either::Right((column, direction * (2.0 * weight * residual * density), 2.0 * weight * residual * length)))
                        }
                    });
                    match slot {
                        None => Ok(terms.map(|(value, _)| value).sum()),
                        Some(slot) => {
                            let (values, partials): (Vec<f64>, Vec<_>) = terms.unzip();
                            let (nodal, spanned): (Vec<_>, Vec<_>) = partials.into_iter().partition_map(convert::identity);
                            let placed = |column: usize, gradient: Vector3<f64>| (0..3).map(move |axis| Triplet::new(column, axis, gradient[axis]));
                            let assembled = |rows: usize, columns: usize, entries: &[Triplet<usize, usize, f64>]| {
                                SparseColMat::<usize, f64>::try_new_from_triplets(rows, columns, entries).map(|summed| summed.to_dense())
                            };
                            let nodal = assembled(free.nrows(), 3, &nodal.into_iter().flat_map(|(column, gradient)| placed(column, gradient)).collect_vec())?;
                            let directional = assembled(spans.nrows(), 3, &spanned.iter().flat_map(|&(column, gradient, _)| placed(column, gradient)).collect_vec())?;
                            let explicit = assembled(spans.nrows(), 1, &spanned.iter().map(|&(column, _, density)| Triplet::new(column, 0, density)).collect_vec())?;
                            let adjoint = network.free.as_ref() * factor.solve(nodal + network.free.as_ref().transpose() * &directional);
                            let gradient = iter::zip(explicit.col(0).iter(), iter::zip(adjoint.row_iter(), spans.row_iter()))
                                .map(|(explicit, (adjoint, span))| explicit - adjoint * span.transpose())
                                .collect_vec();
                            sparse_dense_matmul(
                                MatMut::from_column_major_slice_mut(slot, grouping.ncols(), 1),
                                Accum::Replace,
                                grouping.transpose(),
                                MatRef::from_column_major_slice(&gradient, gradient.len(), 1),
                                1.0,
                                get_global_parallelism(),
                            );
                            Ok(values.into_iter().sum())
                        }
                    }
                },
                settings,
            )
            .map_err(|failure| failure.either(NEVec::new, |failures| failures.into_nonempty_iter().map(FormError::from).collect()))?;
            let densities = grouped(&grouping, solution.point.as_slice());
            let Solved { spans, free, .. } = solved(network, densities.as_view())?;
            Ok(Optimum { solution, form: form(network, free.as_ref(), spans.as_ref(), densities.as_view(), balance(network, spans.as_ref(), densities.as_view())) })
        })
        .collect())
}

fn grouped(grouping: &SparseColMat<usize, f64>, point: &[f64]) -> DVector<f64> {
    let densities = grouping.as_ref() * MatRef::from_column_major_slice(point, grouping.ncols(), 1);
    DVector::from_column_slice(densities.col_as_slice(0))
}
