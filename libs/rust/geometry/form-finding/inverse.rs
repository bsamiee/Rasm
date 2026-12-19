use core::iter;
use core::ops::AddAssign as _;
use std::collections::BTreeMap;

use faer::linalg::solvers::Solve as _;
use faer::{Mat, RowRef};
use nalgebra::{DMatrixView, Isometry3, Point3, Vector3};
use nlopt::Target;
use nonempty_collections::{IntoNonEmptyIterator as _, NEBTreeMap, NEVec, NonEmptyIterator as _};
use rasm_optimization::nonlinear::{Settings, Solution};
use rasm_stats::Bounds;
use rayon::iter::{Either, ParallelIterator as _};
use validated::Validated;

use crate::densities::solved;
use crate::{Form, FormError, Input, Network, balance, form, spans, vector};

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
    let memberships = groups.iter().enumerate().map(|(edge, key)| dimensions.get(key).copied().ok_or(FormError::Entry { input: Input::Groups, index: edge })).collect::<Validated<Vec<_>, _>>();
    let rank = |node: usize| network.index.get(node).copied().flatten();
    let resolved = goals
        .iter()
        .enumerate()
        .map(|(index, &goal)| {
            match goal.measure {
                Measure::Position { node, target } => rank(node).filter(|_| target.iter().copied().all(f64::is_finite)),
                Measure::Plane { node, plane } => rank(node).filter(|_| plane.to_homogeneous().iter().copied().all(f64::is_finite)),
                Measure::Length { edge, target } => (edge < network.edges.len() && target.is_finite() && target >= 0.0).then_some(edge),
                Measure::Force { edge, target } => (edge < network.edges.len() && target.is_finite()).then_some(edge),
            }
            .filter(|_| goal.weight.is_finite() && goal.weight > 0.0)
            .map(|column| (column, goal))
            .ok_or(FormError::Entry { input: Input::Goals, index })
        })
        .collect::<Validated<Vec<_>, _>>();
    let (memberships, resolved) = refusals.map3(memberships, resolved, |(), memberships, resolved| (memberships, resolved)).ok()?;
    let expand = |densities: &mut [f64], point: &[f64]| {
        iter::zip(densities, &memberships).for_each(|(density, &group)| *density = point[group]);
    };
    Ok(starts
        .par_column_iter()
        .map(|start| -> Result<Optimum, NEVec<FormError>> {
            let mut densities = vec![0.0; memberships.len()];
            let mut adjoint = None;
            let objective = |point: &[f64], slot: Option<&mut [f64]>| {
                expand(&mut densities, point);
                evaluate(network, &resolved, &memberships, &densities, &mut adjoint, slot)
            };
            let solution = settings
                .optimize(space, start.into_owned(), Target::Minimize, objective)
                .map_err(|failure| failure.either(NEVec::new, |failures| failures.into_nonempty_iter().map(FormError::from).collect()))?;
            expand(&mut densities, solution.point.as_slice());
            let (_, free) = solved(network, &densities)?;
            let spans = spans(network, free.as_ref());
            Ok(Optimum { solution, form: form(network, free.as_ref(), spans.as_ref(), &densities, balance(network, spans.as_ref(), &densities)) })
        })
        .collect())
}

fn evaluate(network: &Network, goals: &[(usize, Goal)], memberships: &[usize], densities: &[f64], workspace: &mut Option<Mat<f64>>, slot: Option<&mut [f64]>) -> Result<f64, FormError> {
    let (factor, free) = solved(network, densities)?;
    let spans = spans(network, free.as_ref());
    let terms = goals.iter().map(|&(column, Goal { weight, measure })| {
        let edge = |target: f64, density: Option<f64>| {
            let span = spans.row(column);
            let length = span.norm_l2();
            let residual = density.map_or(length - target, |density| density.mul_add(length, -target));
            let slope = 2.0 * weight * residual;
            let explicit = density.map_or(0.0, |_| slope * length);
            let (directional, explicit) = match length {
                0.0 => (Vector3::zeros(), 0.0),
                _ => ((vector(span) / length) * (slope * density.unwrap_or(1.0)), explicit),
            };
            (weight * residual * residual, Either::Right((column, directional, explicit)))
        };
        match measure {
            Measure::Position { target, .. } => {
                let residual = vector(free.row(column)) - target.coords;
                (weight * residual.norm_squared(), Either::Left((column, residual * (2.0 * weight))))
            }
            Measure::Plane { plane, .. } => {
                let normal = plane.rotation * Vector3::z();
                let residual = (vector(free.row(column)) - plane.translation.vector).dot(&normal);
                (weight * residual * residual, Either::Left((column, normal * (2.0 * weight * residual))))
            }
            Measure::Length { target, .. } => edge(target, None),
            Measure::Force { target, .. } => edge(target, Some(densities[column])),
        }
    });
    let scatter = |adjoint: &mut Mat<f64>, gradient: &mut [f64], partial: Either<(usize, Vector3<f64>), (usize, Vector3<f64>, f64)>| {
        let mut add = |node: usize, contribution: Vector3<f64>| {
            adjoint.row_mut(node).add_assign(RowRef::from_slice(contribution.as_slice()));
        };
        match partial {
            Either::Left((node, derivative)) => add(node, derivative),
            Either::Right((edge, derivative, explicit)) => {
                let [first, second] = network.edges[edge].map(|node| network.index[node]);
                first.into_iter().for_each(|node| add(node, derivative));
                second.into_iter().for_each(|node| add(node, -derivative));
                gradient[memberships[edge]] += explicit;
            }
        }
    };
    match slot {
        None => Ok(terms.map(|(value, _)| value).sum()),
        Some(gradient) => {
            let adjoint = workspace.get_or_insert_with(|| Mat::zeros(free.nrows(), 3));
            adjoint.as_mut().fill(0.0);
            gradient.fill(0.0);
            let value = terms.inspect(|&(_, partial)| scatter(adjoint, gradient, partial)).map(|(value, _)| value).sum();
            factor.solve_transpose_in_place(adjoint.as_mut());
            let displacement = |node: usize| network.index[node].map_or_else(Vector3::zeros, |row| vector(adjoint.row(row)));
            iter::zip(memberships, iter::zip(&network.edges, spans.row_iter())).for_each(|(&group, (&ends, span))| {
                let [first, second] = ends.map(displacement);
                gradient[group] -= (first - second).dot(&vector(span));
            });
            Ok(value)
        }
    }
}
