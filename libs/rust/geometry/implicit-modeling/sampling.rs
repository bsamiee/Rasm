use core::borrow::Borrow;
use core::cell::OnceCell;
use core::iter;

use fidget::shape::{MissingVar, ShapeVars};
use fidget::types::Grad;
use fidget::var::{Var, VarMap};
use fidget_core::eval::{BulkEvaluator, Tape as _};
use fidget_jit::{JitBulkFn, JitFloatSliceEval, JitGradSliceEval};
use itertools::process_results;
use nalgebra::{Point3, Vector3, Vector4};

use crate::{Evaluation, ImplicitError, Shape};

// --- [TYPES] ---------------------------------------------------------------------------

pub impl(crate) trait Sample: Default + Send {
    type Eval: BulkEvaluator<Data: Send> + Send;
    fn tape(shape: &Shape) -> &<Self::Eval as BulkEvaluator>::Tape;
    fn coordinate(value: f32, axis: usize) -> <Self::Eval as BulkEvaluator>::Data;
    fn widen(value: <Self::Eval as BulkEvaluator>::Data) -> Option<Self>;
}

impl Sample for f64 {
    type Eval = JitFloatSliceEval;

    fn tape(shape: &Shape) -> &JitBulkFn<f32> { shape.float_tape() }

    fn coordinate(value: f32, _: usize) -> f32 { value }

    fn widen(value: f32) -> Option<Self> { value.is_finite().then_some(Self::from(value)) }
}

impl Sample for (f64, Vector3<f64>) {
    type Eval = JitGradSliceEval;

    fn tape(shape: &Shape) -> &JitBulkFn<Grad> { shape.grad_tape() }

    fn coordinate(value: f32, axis: usize) -> Grad {
        let [dx, dy, dz]: [f32; 3] = Vector3::ith(axis, 1.0).into();
        Grad::new(value, dx, dy, dz)
    }

    fn widen(value: Grad) -> Option<Self> {
        let value = Vector4::from(value);
        value.iter().copied().all(f32::is_finite).then(|| (f64::from(value.w), value.xyz().cast::<f64>()))
    }
}

#[derive(Clone, Copy)]
enum Input {
    Axis(usize),
    Constant(f32),
}

impl Input {
    fn bind(layout: &VarMap, vars: &ShapeVars<f32>) -> Result<Vec<Self>, MissingVar> {
        let mut inputs = vec![Self::Constant(0.0); layout.len().max(1)];
        layout.iter().try_for_each(|(var, slot)| {
            inputs[slot] = match var {
                Var::X => Self::Axis(0),
                Var::Y => Self::Axis(1),
                Var::Z => Self::Axis(2),
                Var::V(var) => Self::Constant(*vars.get(var).ok_or(MissingVar { var })?),
            };
            Ok(())
        })?;
        Ok(inputs)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Default)]
struct Worker<S: Sample> {
    evaluator: S::Eval,
    columns: Vec<Vec<<S::Eval as BulkEvaluator>::Data>>,
}

impl<S: Sample> Worker<S> {
    fn evaluate(&mut self, tape: &<S::Eval as BulkEvaluator>::Tape, inputs: &[Input], start: usize, points: &[Vector3<f32>], output: &mut [S]) -> Result<(), ImplicitError> {
        self.columns.resize_with(inputs.len(), Vec::new);
        iter::zip(self.columns.iter_mut(), inputs).for_each(|(column, &input)| match input {
            Input::Axis(axis) => {
                column.clear();
                column.extend(points.iter().map(|point| S::coordinate(point[axis], axis)));
            }
            Input::Constant(value) => column.resize(points.len(), value.into()),
        });
        let values = self.evaluator.eval(tape, &self.columns)?;
        iter::zip(output, &values[0]).zip(start..).try_for_each(|((sample, &value), index)| {
            *sample = S::widen(value).ok_or(ImplicitError::NotFinite { index })?;
            Ok(())
        })
    }
}

pub(super) struct Sampler<'scope, 'caller, S: Sample> {
    shape: &'scope Shape,
    evaluation: &'scope Evaluation<'caller>,
    vars: &'scope ShapeVars<f32>,
    inputs: OnceCell<Vec<Input>>,
    workers: Vec<Worker<S>>,
    positions: Vec<Vector3<f32>>,
    samples: Vec<S>,
}

impl<'scope, 'caller, S: Sample> Sampler<'scope, 'caller, S> {
    pub(super) const fn new(shape: &'scope Shape, evaluation: &'scope Evaluation<'caller>, vars: &'scope ShapeVars<f32>) -> Self {
        Self { shape, evaluation, vars, inputs: OnceCell::new(), workers: Vec::new(), positions: Vec::new(), samples: Vec::new() }
    }

    pub(super) fn evaluate(&mut self, positions: impl IntoIterator<Item = Vector3<f32>>) -> Result<&[S], ImplicitError> {
        self.positions.clear();
        let finite = positions.into_iter().enumerate().map(|(index, position)| position.iter().copied().all(f32::is_finite).then_some(position).ok_or(ImplicitError::NotFinite { index }));
        process_results(finite, |points| self.positions.extend(points))?;
        self.samples.resize_with(self.positions.len(), S::default);
        match self.positions.as_slice() {
            [] => Ok(&self.samples),
            points => {
                self.evaluation.poll()?;
                let tape = S::tape(self.shape);
                let inputs = self.inputs.get_or_try_init(|| Input::bind(tape.vars(), self.vars))?;
                self.evaluation.batches(&mut self.workers, points, &mut self.samples, |worker, start, coordinates, output| worker.evaluate(tape, inputs, start, coordinates, output))?;
                Ok(&self.samples)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn sample<S>(shape: &Shape, evaluation: &Evaluation<'_>, points: impl IntoIterator<Item: Borrow<Point3<f64>>>) -> Result<Vec<S>, ImplicitError>
where S: Sample {
    let vars = shape.bind(evaluation, shape.origin, None);
    let mut sampler = Sampler::new(shape, evaluation, &vars);
    sampler.evaluate(points.into_iter().map(|point| (*point.borrow() - shape.origin).cast::<f32>()))?;
    Ok(sampler.samples)
}
