use core::borrow::Borrow;
use core::iter;
use core::num::NonZero;
use core::ops::ControlFlow;

use nalgebra::{Point3, Vector3};

use crate::sampling::{Sample, Sampler};
use crate::{Evaluation, ImplicitError, Shape};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn project(
    shape: &Shape,
    evaluation: &Evaluation<'_>,
    tolerance: f64,
    iterations: NonZero<u32>,
    points: impl IntoIterator<Item: Borrow<Point3<f64>>>,
) -> Result<Vec<Option<Point3<f64>>>, ImplicitError> {
    let origin = shape.origin;
    let mut gradients = Sampler::<(f64, Vector3<f64>)>::new(shape, evaluation, evaluation.variables());
    let inputs = points.into_iter().map(|point| *point.borrow()).enumerate().collect::<Vec<_>>();
    let mut projected = vec![None; inputs.len()];

    let mut advance = |pending: Vec<(usize, Point3<f64>)>, samples: &[(f64, Vector3<f64>)]| {
        iter::zip(pending, samples)
            .filter_map(|((index, point), &(value, gradient))| match value {
                value if value.abs() <= tolerance => {
                    projected[index] = Some(point);
                    None
                }
                value => Some((index, point - newton_displacement(value, gradient).unwrap_or_default())),
            })
            .collect()
    };
    let next = (0..iterations.get()).try_fold(inputs, |pending, _| match &pending {
        [] => ControlFlow::Break(Ok(pending)),
        _ => match active(&mut gradients, origin, &pending) {
            Err(error) => ControlFlow::Break(Err(error)),
            Ok(samples) => ControlFlow::Continue(advance(pending, samples)),
        },
    });

    let pending = match next {
        ControlFlow::Break(result) => result?,
        ControlFlow::Continue(unresolved) => unresolved,
    };
    let mut scalar = Sampler::<f64>::new(shape, evaluation, evaluation.variables());
    let samples = active(&mut scalar, origin, &pending)?;
    iter::zip(pending, samples).for_each(|((index, point), value)| projected[index] = (value.abs() <= tolerance).then_some(point));
    Ok(projected)
}

fn active<'samples, S>(sampler: &'samples mut Sampler<'_, '_, S>, origin: Point3<f64>, pending: &[(usize, Point3<f64>)]) -> Result<&'samples [S], ImplicitError>
where S: Sample {
    sampler.evaluate(pending, |&(_, point)| (point - origin).cast::<f32>()).map_err(|error| match error {
        ImplicitError::NotFinite { index } => ImplicitError::NotFinite { index: pending[index].0 },
        other => other,
    })
}

pub(super) fn newton_displacement(value: f64, gradient: Vector3<f64>) -> Option<Vector3<f64>> {
    let squared = gradient.norm_squared();
    (squared > 0.0).then(|| gradient * (value / squared))
}
