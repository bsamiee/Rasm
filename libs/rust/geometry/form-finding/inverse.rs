use core::iter;
use std::collections::BTreeMap;

use nalgebra::{DMatrixView, Isometry3, Point3, Vector3};
use nlopt::Target;
use nonempty_collections::{IntoNonEmptyIterator as _, NEBTreeMap, NEVec, NonEmptyIterator as _};
use rasm_optimization::nonlinear::{Settings, Solution};
use rasm_stats::Bounds;
use rayon::iter::{Either, ParallelIterator as _};
use validated::Validated;

use crate::densities::Equations;
use crate::network::{norm, span};
use crate::{Form, FormError, Input, Network};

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
    let expected = network.edges.len();
    let shape = Validated::from((groups.len() == expected).ok_or(FormError::Shape { input: Input::Groups, expected, found: groups.len() }));
    let memberships = groups.iter().enumerate().map(|(edge, key)| dimensions.get(key).copied().ok_or(FormError::Entry { input: Input::Groups, index: edge })).collect::<Validated<Vec<_>, _>>();
    let free = |node: usize| network.ranks.get(node).copied().flatten().is_some();
    let targets = goals
        .iter()
        .enumerate()
        .map(|(index, &goal)| {
            let valid = match goal.measure {
                Measure::Position { node, target } => free(node) && target.iter().copied().all(f64::is_finite),
                Measure::Plane { node, plane } => free(node) && plane.to_homogeneous().iter().copied().all(f64::is_finite),
                Measure::Length { edge, target } => edge < network.edges.len() && target.is_finite() && target >= 0.0,
                Measure::Force { edge, target } => edge < network.edges.len() && target.is_finite(),
            };
            (valid && goal.weight.is_finite() && goal.weight > 0.0).then_some(()).ok_or(FormError::Entry { input: Input::Goals, index })
        })
        .collect::<Validated<(), _>>();
    let memberships = shape.map3(memberships, targets, |(), memberships, ()| memberships).ok()?;
    Ok(starts
        .par_column_iter()
        .map(|start| {
            let mut equations = Equations::new(network)?;
            let objective = |point: &[f64], slot: Option<&mut [f64]>| evaluate(network, goals, &memberships, point, &mut equations, slot);
            let solution = settings
                .optimize(space.values().into_iter().copied().map(Bounds::into_inner), start.into_owned(), Target::Minimize, objective)
                .map_err(|failure| failure.either(NEVec::new, |failures| failures.into_nonempty_iter().map(FormError::from).collect()))?;
            let form = equations.form(|edge| solution.point[memberships[edge]])?;
            Ok(Optimum { solution, form })
        })
        .collect())
}

fn evaluate(network: &Network, goals: &[Goal], memberships: &[usize], point: &[f64], equations: &mut Equations<'_>, mut slot: Option<&mut [f64]>) -> Result<f64, FormError> {
    let density = |edge| point[memberships[edge]];
    let (positions, rhs, adjoint) = equations.solve(density)?;
    slot.as_deref_mut().into_iter().for_each(|gradient| {
        rhs.fill([0.0; 3]);
        gradient.fill(0.0);
    });
    let add = |sensitivity: &mut [[f64; 3]], node: usize, contribution: Vector3<f64>| {
        network.ranks[node].into_iter().for_each(|row| {
            iter::zip(&mut sensitivity[row], contribution.iter()).for_each(|(partial, value)| *partial += value);
        });
    };
    let value = goals
        .iter()
        .map(|&Goal { weight, measure }| {
            let scale = weight.sqrt();
            let edge_term = |edge: usize, target: f64, force_density: Option<f64>| {
                let span = span(positions, network.edges[edge]);
                let length = norm(span);
                let residual = scale * force_density.map_or(length - target, |weight_per_length| weight_per_length.mul_add(length, -target));
                let slope = scale * residual;
                let derivative = match length {
                    0.0 => Vector3::zeros(),
                    _ => (((span / length) * force_density.unwrap_or(1.0)) * slope) * 2.0,
                };
                let explicit = force_density.map_or(0.0, |_| (slope * length) * 2.0);
                (residual * residual, Either::Right((edge, derivative, explicit)))
            };
            let (value, partial) = match measure {
                Measure::Position { node, target } => {
                    let residual = (positions[node] - target) * scale;
                    (residual.norm_squared(), Either::Left((node, (residual * scale) * 2.0)))
                }
                Measure::Plane { node, plane } => {
                    let normal = plane.rotation * Vector3::z();
                    let residual = (positions[node].coords - plane.translation.vector).dot(&normal) * scale;
                    (residual * residual, Either::Left((node, ((normal * scale) * residual) * 2.0)))
                }
                Measure::Length { edge, target } => edge_term(edge, target, None),
                Measure::Force { edge, target } => edge_term(edge, target, Some(density(edge))),
            };
            slot.as_deref_mut().into_iter().for_each(|gradient| match partial {
                Either::Left((node, derivative)) => add(rhs, node, derivative),
                Either::Right((edge, derivative, explicit)) => {
                    let [first, second] = network.edges[edge];
                    add(rhs, first, derivative);
                    add(rhs, second, -derivative);
                    gradient[memberships[edge]] += explicit;
                }
            });
            value
        })
        .sum();
    slot.map_or(Ok(value), |gradient| {
        adjoint(rhs)?;
        let displacement = |node: usize| network.ranks[node].map_or_else(Vector3::zeros, |row| rhs[row].into());
        iter::zip(memberships, &network.edges).for_each(|(&group, &ends)| {
            let [first, second] = ends.map(displacement);
            gradient[group] -= (first - second).dot(&span(positions, ends));
        });
        Ok(value)
    })
}
