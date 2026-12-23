use core::iter;
use std::collections::BTreeMap;

use nalgebra::{DMatrixView, Isometry3, Point3, Vector3};
use nlopt::Target;
use nonempty_collections::{IntoNonEmptyIterator as _, NEBTreeMap, NEVec, NonEmptyIterator as _};
use rasm_optimization::nonlinear::{Settings, Solution};
use rasm_stats::Bounds;
use rayon::iter::ParallelIterator as _;
use validated::Validated;

use crate::densities::Workspace;
use crate::network::{norm, span};
use crate::{Form, FormError, Input, Network};

// --- [TYPES] ---------------------------------------------------------------------------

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

#[derive(Clone, Copy)]
enum Observation {
    Position { row: usize, target: Point3<f64> },
    Plane { row: usize, origin: Vector3<f64>, normal: Vector3<f64> },
    Edge { ends: [usize; 2], target: f64, force: Option<usize> },
}

impl Observation {
    fn residual(
        self,
        scale: f64,
        network: &Network,
        positions: &[Point3<f64>],
        grouped: impl FnOnce(usize) -> (usize, f64),
        slot: Option<&mut [f64]>,
        mut add: impl FnMut(usize, Vector3<f64>),
    ) -> f64 {
        match self {
            Self::Position { row, target } => {
                let residual = (positions[network.free[row]] - target) * scale;
                slot.into_iter().for_each(|_| add(row, (residual * scale) * 2.0));
                residual.norm_squared()
            }
            Self::Plane { row, origin, normal } => {
                let residual = (positions[network.free[row]].coords - origin).dot(&normal) * scale;
                slot.into_iter().for_each(|_| add(row, ((normal * scale) * residual) * 2.0));
                residual * residual
            }
            Self::Edge { ends: [first, second], target, force } => {
                let span = span(positions, [first, second]);
                let length = norm(span);
                let density = force.map(grouped);
                let weight_per_length = density.map(|(_, weight)| weight);
                let residual = scale * weight_per_length.map_or(length - target, |weight| weight.mul_add(length, -target));
                slot.into_iter().for_each(|gradient| {
                    let slope = scale * residual;
                    let derivative = match length {
                        0.0 => Vector3::zeros(),
                        _ => (((span / length) * weight_per_length.unwrap_or(1.0)) * slope) * 2.0,
                    };
                    network.rank(first).into_iter().for_each(|row| add(row, derivative));
                    network.rank(second).into_iter().for_each(|row| add(row, -derivative));
                    density.into_iter().for_each(|(group, _)| gradient[group] = (slope * length).mul_add(2.0, gradient[group]));
                });
                residual * residual
            }
        }
    }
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

    let observations = goals
        .iter()
        .enumerate()
        .map(|(index, &Goal { weight, measure })| {
            let observation = match measure {
                Measure::Position { node, target } => network.rank(node).filter(|_| target.iter().copied().all(f64::is_finite)).map(|row| Observation::Position { row, target }),
                Measure::Plane { node, plane } => network.rank(node).filter(|_| plane.to_homogeneous().iter().copied().all(f64::is_finite)).map(|row| Observation::Plane {
                    row,
                    origin: plane.translation.vector,
                    normal: plane.rotation * Vector3::z(),
                }),
                Measure::Length { edge, target } => network.edges.get(edge).filter(|_| target.is_finite() && target >= 0.0).map(|&ends| Observation::Edge { ends, target, force: None }),
                Measure::Force { edge, target } => network.edges.get(edge).filter(|_| target.is_finite()).map(|&ends| Observation::Edge { ends, target, force: Some(edge) }),
            };
            observation.filter(|_| weight.is_finite() && weight > 0.0).map(|observation| (weight.sqrt(), observation)).ok_or(FormError::Entry { input: Input::Goals, index })
        })
        .collect::<Validated<Vec<_>, _>>();

    let (memberships, observations) = shape.map3(memberships, observations, |(), memberships, observations| (memberships, observations)).ok()?;
    Ok(starts
        .par_column_iter()
        .map(|start| {
            let mut workspace = Workspace::new(network)?;
            let mut last = Vec::new();
            let objective = |point: &[f64], slot: Option<&mut [f64]>| {
                let value = evaluate(network, &observations, &memberships, point, &mut workspace, slot)?;
                last.clear();
                last.extend_from_slice(point);
                Ok(value)
            };
            let solution = settings
                .optimize(space.values().into_iter().copied().map(Bounds::into_inner), start.into_owned(), Target::Minimize, objective)
                .map_err(|failure| failure.either(NEVec::new, |failures| failures.into_nonempty_iter().map(FormError::from).collect()))?;
            let density = |edge| solution.point[memberships[edge]];
            match last.as_slice() {
                previous if previous.iter().map(|value| value.to_bits()).eq(solution.point.iter().map(|value| value.to_bits())) => Ok(()),
                _ => workspace.solve(density).map(drop),
            }?;
            let form = workspace.into_form(density);
            Ok(Optimum { solution, form })
        })
        .collect())
}

fn evaluate(network: &Network, observations: &[(f64, Observation)], memberships: &[usize], point: &[f64], workspace: &mut Workspace<'_>, mut slot: Option<&mut [f64]>) -> Result<f64, FormError> {
    let (positions, rhs, adjoint) = workspace.solve(|edge| point[memberships[edge]])?;
    slot.as_deref_mut().into_iter().for_each(|gradient| {
        rhs.fill([0.0; 3]);
        gradient.fill(0.0);
    });

    let mut add = |row: usize, contribution: Vector3<f64>| {
        iter::zip(&mut rhs[row], contribution.iter()).for_each(|(partial, value)| *partial += value);
    };
    let grouped = |edge: usize| {
        let group = memberships[edge];
        (group, point[group])
    };
    let value = observations.iter().map(|&(scale, observation)| observation.residual(scale, network, positions, grouped, slot.as_deref_mut(), &mut add)).sum();

    slot.map_or(Ok(value), |gradient| {
        adjoint(rhs)?;
        let displacement = |node: usize| network.rank(node).map_or_else(Vector3::zeros, |row| rhs[row].into());
        iter::zip(memberships, &network.edges).for_each(|(&group, &ends)| {
            let [first, second] = ends.map(displacement);
            gradient[group] -= (first - second).dot(&span(positions, ends));
        });
        Ok(value)
    })
}
