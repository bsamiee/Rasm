use std::sync::OnceLock;

use derive_where::derive_where;
use fidget::shape::{EzShape as _, ShapeTape, ShapeVars};
use fidget::types::{Grad, Interval};
use fidget::var::Var;
use fidget_core::context::Tree;
use fidget_jit::{JitBulkFn, JitShape, JitTracingFn};
use nalgebra::{Isometry3, Point3, Vector3};
use parry3d_f64::bounding_volume::Aabb;

use crate::ImplicitError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Field {
    pub origin: Point3<f64>,
    pub tree: Tree,
}

impl Field {
    #[must_use]
    pub fn place(&self, pose: Isometry3<f64>) -> Self { Self { origin: pose * self.origin, tree: self.tree.remap_affine(nalgebra::convert(pose.rotation.inverse())) } }
}

#[derive_where(Debug)]
pub struct Shape {
    pub(super) origin: Point3<f64>,
    #[derive_where(skip)]
    pub(super) jit: JitShape,
    #[derive_where(skip)]
    tree: Tree,

    #[derive_where(skip)]
    pub(super) float: OnceLock<JitBulkFn<f32>>,
    #[derive_where(skip)]
    pub(super) grad: OnceLock<JitBulkFn<Grad>>,
    #[derive_where(skip)]
    interval: OnceLock<ShapeTape<JitTracingFn<Interval>>>,

    #[derive_where(skip)]
    framed: OnceLock<(Box<Self>, [Var; 6])>,
}

impl From<Field> for Shape {
    fn from(Field { origin, tree }: Field) -> Self {
        Self { origin, jit: JitShape::from_tree(&tree), tree, float: OnceLock::new(), grad: OnceLock::new(), interval: OnceLock::new(), framed: OnceLock::new() }
    }
}

impl Shape {
    pub(super) fn framed(&self, center: Point3<f64>, half: Option<Vector3<f32>>, parameters: &ShapeVars<f32>) -> (&Self, Option<ShapeVars<f32>>) {
        match half {
            None if center == self.origin => (self, None),
            half => {
                let (shape, keys) = self.framed.get_or_init(|| {
                    let (x, y, z) = Tree::axes();
                    let vars = core::array::from_fn(|_| Var::new());
                    let [ox, oy, oz, hx, hy, hz] = vars.map(Tree::from);
                    let tree = self.tree.remap_xyz(x.add(ox), y.add(oy), z.add(oz)).max((x.abs() - hx).max(y.abs() - hy).max(z.abs() - hz));
                    (Box::new(Self::from(Field { origin: self.origin, tree })), vars)
                });
                let offset = (center - self.origin).cast::<f32>();
                let extents = half.unwrap_or_else(|| Vector3::repeat(f32::INFINITY));
                let mut vars = ShapeVars::new();
                parameters.into_iter().map(|(&key, &value)| (key, value)).chain(keys.iter().filter_map(Var::index).zip(offset.iter().chain(&extents).copied())).for_each(|(key, value)| {
                    vars.insert(key, value);
                });
                (shape, Some(vars))
            }
        }
    }

    pub(super) fn trace<'scope>(&'scope self, vars: &'scope ShapeVars<f32>, offset: Vector3<f64>) -> impl FnMut(Aabb) -> Result<Interval, ImplicitError> + 'scope {
        let mut evaluator = JitShape::new_interval_eval();
        move |cell| {
            let tape = self.interval.get_or_init(|| self.jit.ez_interval_tape());
            let mins = <[f64; 3]>::from(cell.mins);
            let maxs = <[f64; 3]>::from(cell.maxs);
            let [x, y, z] = core::array::from_fn(|axis| {
                let (min, max) = (mins[axis] + offset[axis], maxs[axis] + offset[axis]);
                let lower = min.cast::<f32>();
                let upper = max.cast::<f32>();
                Interval::new(
                    match lower {
                        value if f64::from(value) > min => value.next_down(),
                        value => value,
                    },
                    match upper {
                        value if f64::from(value) < max => value.next_up(),
                        value => value,
                    },
                )
            });
            Ok(evaluator.eval_with_vars(tape, x, y, z, vars)?.0)
        }
    }
}
