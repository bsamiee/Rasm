use core::range::RangeInclusive;
use core::{array, iter};
use std::sync::OnceLock;

use derive_where::derive_where;
use fidget::shape::{EzShape as _, ShapeTape, ShapeTracingEval, ShapeVars};
use fidget::types::{Grad, Interval};
use fidget::var::Var;
use fidget_core::context::Tree;
use fidget_core::eval::Function;
use fidget_jit::{JitBulkFn, JitFunction, JitIntervalEval, JitShape, JitTracingFn};
use nalgebra::{Isometry3, Point3, Vector3};

use crate::{Evaluation, ImplicitError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Field {
    pub origin: Point3<f64>,
    pub tree: Tree,
}

impl Field {
    #[must_use]
    pub fn place(&self, pose: Isometry3<f64>) -> Self { Self { origin: pose * self.origin, tree: self.tree.remap_affine(nalgebra::convert(pose.rotation.inverse())) } }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive_where(Debug)]
pub struct Shape {
    pub(super) origin: Point3<f64>,
    #[derive_where(skip)]
    pub(super) jit: JitShape,
    bounds_vars: [Var; 6],
    #[derive_where(skip)]
    float: OnceLock<JitBulkFn<f32>>,
    #[derive_where(skip)]
    grad: OnceLock<JitBulkFn<Grad>>,
    #[derive_where(skip)]
    interval: OnceLock<ShapeTape<JitTracingFn<Interval>>>,
}

impl From<Field> for Shape {
    fn from(Field { origin, tree }: Field) -> Self {
        let (x, y, z) = Tree::axes();
        let bounds_vars = array::from_fn(|_| Var::new());
        let [ox, oy, oz, hx, hy, hz] = bounds_vars.map(Tree::from);
        let jit = JitShape::from(tree.remap_xyz(x.clone() + ox, y.clone() + oy, z.clone() + oz).max((x.abs() - hx).max(y.abs() - hy).max(z.abs() - hz)));
        Self { origin, jit, bounds_vars, float: OnceLock::new(), grad: OnceLock::new(), interval: OnceLock::new() }
    }
}

impl Shape {
    pub(super) fn float_tape(&self) -> &JitBulkFn<f32> { self.float.get_or_init(|| self.jit.inner().float_slice_tape(<JitFunction as Function>::TapeStorage::default())) }

    pub(super) fn grad_tape(&self) -> &JitBulkFn<Grad> { self.grad.get_or_init(|| self.jit.inner().grad_slice_tape(<JitFunction as Function>::TapeStorage::default())) }

    pub(super) fn bind(&self, evaluation: &Evaluation<'_>, center: Point3<f64>, half: Option<Vector3<f32>>) -> ShapeVars<f32> {
        let offset = (center - self.origin).cast::<f32>();
        let half = half.unwrap_or_else(|| Vector3::repeat(f32::INFINITY));
        let mut bound = ShapeVars::new();
        evaluation
            .vars
            .into_iter()
            .flatten()
            .map(|(&index, &value)| (index, value))
            .chain(iter::zip(self.bounds_vars, iter::chain(&offset, &half)).filter_map(|(var, &value)| var.index().map(|index| (index, value))))
            .for_each(|(index, value)| {
                bound.insert(index, value);
            });
        bound
    }

    pub(super) fn interval(
        &self,
        evaluator: &mut ShapeTracingEval<JitIntervalEval>,
        vars: &ShapeVars<f32>,
        RangeInclusive { start, last }: RangeInclusive<Vector3<f32>>,
    ) -> Result<Interval, ImplicitError> {
        let tape = self.interval.get_or_init(|| self.jit.ez_interval_tape());
        let [x, y, z]: [Interval; 3] = start.zip_map(&last, Interval::new).into();
        Ok(evaluator.eval_with_vars(tape, x, y, z, vars)?.0)
    }
}
