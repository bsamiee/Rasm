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
    let vars = shape.bind(evaluation, shape.origin, None);
    let mut gradients = Sampler::<(f64, Vector3<f64>)>::new(shape, evaluation, &vars);
    let mut pending = points.into_iter().map(|point| *point.borrow()).enumerate().collect::<Vec<_>>();
    let mut projected = vec![None; pending.len()];
    let mut advance = |active_points: &mut Vec<(usize, Point3<f64>)>, samples: &[(f64, Vector3<f64>)]| {
        let mut values = samples.iter().copied();
        active_points.retain_mut(|(index, point)| match values.next() {
            Some((value, _)) if value.abs() <= tolerance => {
                projected[*index] = Some(*point);
                false
            }
            Some((value, gradient)) => {
                *point -= newton_displacement(value, gradient).unwrap_or_default();
                true
            }
            None => false,
        });
    };
    (0..iterations.get())
        .try_for_each(|_| match pending.as_slice() {
            [] => ControlFlow::Break(Ok(())),
            active_points => match active(&mut gradients, shape.origin, active_points) {
                Err(error) => ControlFlow::Break(Err(error)),
                Ok(samples) => {
                    advance(&mut pending, samples);
                    ControlFlow::Continue(())
                }
            },
        })
        .break_value()
        .transpose()?;
    let mut scalar = Sampler::<f64>::new(shape, evaluation, &vars);
    let samples = active(&mut scalar, shape.origin, &pending)?;
    iter::zip(pending, samples).for_each(|((index, point), value)| projected[index] = (value.abs() <= tolerance).then_some(point));
    Ok(projected)
}

fn active<'samples, S>(sampler: &'samples mut Sampler<'_, '_, S>, origin: Point3<f64>, pending: &[(usize, Point3<f64>)]) -> Result<&'samples [S], ImplicitError>
where S: Sample {
    sampler.evaluate(pending.iter().map(|&(_, point)| (point - origin).cast::<f32>())).map_err(|error| match error {
        ImplicitError::NotFinite { index } => ImplicitError::NotFinite { index: pending[index].0 },
        other => other,
    })
}

pub(super) fn newton_displacement(value: f64, gradient: Vector3<f64>) -> Option<Vector3<f64>> {
    let squared = gradient.norm_squared();
    (squared > 0.0).then(|| gradient * (value / squared))
}
