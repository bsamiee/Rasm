use core::borrow::Borrow;
use core::cell::OnceCell;
use core::iter;

use fidget::shape::{MissingVar, ShapeVars};
use fidget::types::Grad;
use fidget::var::Var;
use fidget_core::eval::{BulkEvaluator, Function, Tape as _};
use fidget_jit::{JitBulkFn, JitFloatSliceEval, JitFunction, JitGradSliceEval};
use nalgebra::{Point3, Vector3, Vector4};

use crate::{Evaluation, ImplicitError, Shape};

// --- [TYPES] ---------------------------------------------------------------------------

pub impl(crate) trait Sample: Default + Send {
    type Eval: BulkEvaluator<Data: Send + Sync, Tape: Sync> + Send;
    fn tape(shape: &Shape) -> &<Self::Eval as BulkEvaluator>::Tape;
    fn coordinate(value: f32, axis: usize) -> <Self::Eval as BulkEvaluator>::Data;
    fn widen(value: <Self::Eval as BulkEvaluator>::Data) -> Option<Self>;
}

impl Sample for f64 {
    type Eval = JitFloatSliceEval;

    fn tape(shape: &Shape) -> &JitBulkFn<f32> { shape.float.get_or_init(|| shape.jit.inner().float_slice_tape(<JitFunction as Function>::TapeStorage::default())) }

    fn coordinate(value: f32, _: usize) -> f32 { value }

    fn widen(value: f32) -> Option<Self> { value.is_finite().then_some(Self::from(value)) }
}

impl Sample for (f64, Vector3<f64>) {
    type Eval = JitGradSliceEval;

    fn tape(shape: &Shape) -> &JitBulkFn<Grad> { shape.grad.get_or_init(|| shape.jit.inner().grad_slice_tape(<JitFunction as Function>::TapeStorage::default())) }

    fn coordinate(value: f32, axis: usize) -> Grad {
        let [dx, dy, dz]: [f32; 3] = Vector3::ith(axis, 1.0).into();
        Grad::new(value, dx, dy, dz)
    }

    fn widen(value: Grad) -> Option<Self> {
        let value = Vector4::from(value);
        value.iter().copied().all(f32::is_finite).then(|| (f64::from(value.w), value.xyz().cast::<f64>()))
    }
}

// --- [EVALUATION] ----------------------------------------------------------------------

#[derive(Default)]
struct Worker<S: Sample> {
    evaluator: S::Eval,
    columns: Vec<Vec<<S::Eval as BulkEvaluator>::Data>>,
}

impl<S: Sample> Worker<S> {
    fn evaluate<P>(
        &mut self,
        tape: &<S::Eval as BulkEvaluator>::Tape,
        (axes, parameters): &([Option<usize>; 3], Vec<<S::Eval as BulkEvaluator>::Data>),
        start: usize,
        points: &[P],
        output: &mut [S],
        position: impl Fn(&P) -> Vector3<f32>,
    ) -> Result<(), ImplicitError> {
        self.columns.resize_with(parameters.len(), Vec::new);
        iter::zip(&mut self.columns, parameters).for_each(|(column, &value)| column.resize(points.len(), value));
        axes.iter().enumerate().filter_map(|(axis, slot)| slot.map(|slot| (axis, slot))).for_each(|(axis, slot)| {
            let column = &mut self.columns[slot];
            column.clear();
            column.extend(points.iter().map(|point| S::coordinate(position(point)[axis], axis)));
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
    vars: &'scope ShapeVars<f32>,
    evaluation: &'scope Evaluation<'caller>,
    slots: OnceCell<([Option<usize>; 3], Vec<<S::Eval as BulkEvaluator>::Data>)>,
    workers: Vec<Worker<S>>,
    samples: Vec<S>,
}

impl<'scope, 'caller, S: Sample> Sampler<'scope, 'caller, S> {
    pub(super) const fn new(shape: &'scope Shape, evaluation: &'scope Evaluation<'caller>, vars: &'scope ShapeVars<f32>) -> Self {
        Self { shape, vars, evaluation, slots: OnceCell::new(), workers: Vec::new(), samples: Vec::new() }
    }

    pub(super) fn evaluate<P>(&mut self, points: &[P], position: impl Fn(&P) -> Vector3<f32> + Sync) -> Result<&[S], ImplicitError>
    where P: Sync {
        self.samples.resize_with(points.len(), S::default);
        let vars = self.vars;
        let prepare = |tape: &<S::Eval as BulkEvaluator>::Tape| {
            let layout = tape.vars();
            let mut parameters = vec![0.0.into(); layout.len().max(1)];
            layout.iter().try_for_each(|(var, slot)| match var {
                Var::V(var) => {
                    parameters[slot] = (*vars.get(var).ok_or(MissingVar { var })?).into();
                    Ok(())
                }
                Var::X | Var::Y | Var::Z => Ok(()),
            })?;
            Ok::<_, MissingVar>(([Var::X, Var::Y, Var::Z].map(|axis| layout.get(&axis)), parameters))
        };
        match points {
            [] => Ok(&self.samples),
            points => {
                points.iter().position(|point| !position(point).iter().copied().all(f32::is_finite)).map_or(Ok(()), |index| Err(ImplicitError::NotFinite { index }))?;
                self.evaluation.poll()?;
                let tape = S::tape(self.shape);
                let slots = self.slots.get_or_try_init(|| prepare(tape))?;
                self.evaluation.batches(&mut self.workers, points, &mut self.samples, |worker, start, coordinates, output| worker.evaluate(tape, slots, start, coordinates, output, &position))?;
                Ok(&self.samples)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn sample<S>(shape: &Shape, evaluation: &Evaluation<'_>, points: impl IntoIterator<Item: Borrow<Point3<f64>>>) -> Result<Vec<S>, ImplicitError>
where S: Sample {
    let points = points.into_iter().map(|point| (*point.borrow() - shape.origin).cast::<f32>()).collect::<Vec<_>>();
    let mut sampler = Sampler::new(shape, evaluation, evaluation.variables());
    sampler.evaluate(&points, |&point| point)?;
    Ok(sampler.samples)
}
