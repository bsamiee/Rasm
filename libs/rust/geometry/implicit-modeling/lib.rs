#![feature(array_try_map, const_trait_impl, control_flow_into_value, default_field_values, float_conversions, impl_restriction, integer_casts)]

use core::borrow::Borrow;
use core::num::{NonZero, TryFromIntError};
use core::ops::ControlFlow;
use core::range::RangeInclusive;
use core::{array, iter};
use std::sync::OnceLock;

use derive_where::derive_where;
use fidget::render::{CancelToken, ThreadPool};
use fidget::shape::{EzShape as _, ShapeBulkEval, ShapeBulkEvalError, ShapeTape, ShapeTracingEval, ShapeTracingEvalError, ShapeVars, Transformable};
use fidget::types::{Grad, Interval};
use fidget::var::Var;
use fidget_core::context::Tree;
use fidget_core::eval::{BulkEvaluator, TracingEvaluator};
use fidget_jit::{JitFloatSliceEval, JitGradSliceEval, JitIntervalEval, JitShape};
use itertools::{Itertools as _, iproduct};
use nalgebra::{Isometry3, Point3, Vector3, Vector4};
use parry3d_f64::shape::TriMeshBuilderError;
use rayon::iter::{IndexedParallelIterator as _, ParallelIterator as _};
use rayon::slice::{ParallelSlice as _, ParallelSliceMut as _};

// --- [TYPES] ---------------------------------------------------------------------------

pub impl(crate) trait Sample: Default + Send {
    type Eval: BulkEvaluator<Data: Default + Transformable + Sync>;
    fn tape(shape: &Shape) -> &ShapeTape<<Self::Eval as BulkEvaluator>::Tape>;
    fn seed(position: Vector3<f32>) -> [<Self::Eval as BulkEvaluator>::Data; 3];
    fn widen(value: <Self::Eval as BulkEvaluator>::Data) -> Option<Self>;
}

impl Sample for f64 {
    type Eval = JitFloatSliceEval;
    fn tape(shape: &Shape) -> &ShapeTape<<Self::Eval as BulkEvaluator>::Tape> { shape.float.get_or_init(|| shape.jit.ez_float_slice_tape()) }
    fn seed(position: Vector3<f32>) -> [f32; 3] { position.into() }
    fn widen(value: f32) -> Option<Self> { value.is_finite().then_some(Self::from(value)) }
}

impl Sample for (f64, Vector3<f64>) {
    type Eval = JitGradSliceEval;
    fn tape(shape: &Shape) -> &ShapeTape<<Self::Eval as BulkEvaluator>::Tape> { shape.grad.get_or_init(|| shape.jit.ez_grad_slice_tape()) }
    fn seed(position: Vector3<f32>) -> [Grad; 3] {
        let [x, y, z]: [f32; 3] = position.into();
        [Grad::new(x, 1.0, 0.0, 0.0), Grad::new(y, 0.0, 1.0, 0.0), Grad::new(z, 0.0, 0.0, 1.0)]
    }
    fn widen(value: Grad) -> Option<Self> {
        let value = Vector4::from(value);
        value.iter().copied().all(f32::is_finite).then(|| (f64::from(value.w), value.xyz().cast::<f64>()))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Classification {
    Inside,
    Straddling,
    Outside,
}

impl From<Interval> for Classification {
    fn from(value: Interval) -> Self {
        match (value.upper() < 0.0, value.lower() > 0.0) {
            (true, _) => Self::Inside,
            (false, true) => Self::Outside,
            (false, false) => Self::Straddling,
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Field {
    pub origin: Point3<f64>,
    pub tree: Tree,
}

#[derive_where(Debug)]
pub struct Shape {
    origin: Point3<f64>,
    bounds_vars: [Var; 6],
    #[derive_where(skip)]
    float: OnceLock<ShapeTape<<JitFloatSliceEval as BulkEvaluator>::Tape>>,
    #[derive_where(skip)]
    grad: OnceLock<ShapeTape<<JitGradSliceEval as BulkEvaluator>::Tape>>,
    #[derive_where(skip)]
    interval: OnceLock<ShapeTape<<JitIntervalEval as TracingEvaluator>::Tape>>,
    #[derive_where(skip)]
    jit: JitShape,
}

impl From<Field> for Shape {
    fn from(Field { origin, tree }: Field) -> Self {
        let (x, y, z) = Tree::axes();
        let bounds_vars = array::from_fn(|_| Var::new());
        let [ox, oy, oz, hx, hy, hz] = bounds_vars.map(Tree::from);
        let jit = JitShape::from(tree.remap_xyz(x.clone() + ox, y.clone() + oy, z.clone() + oz).max((x.abs() - hx).max(y.abs() - hy).max(z.abs() - hz)));
        Self { origin, bounds_vars, float: OnceLock::new(), grad: OnceLock::new(), interval: OnceLock::new(), jit }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Domain {
    center: Point3<f64>,
    half: Vector3<f32>,
}

impl Domain {
    #[must_use]
    pub fn new(RangeInclusive { start, last }: RangeInclusive<Point3<f64>>) -> Option<Self> {
        let half_f64 = (last - start) / 2.0;
        Some(half_f64.cast::<f32>()).filter(|half| half.iter().all(|&extent| extent.is_normal() && extent > 0.0)).map(|half| Self { center: start + half_f64, half })
    }
}

impl From<Domain> for RangeInclusive<Point3<f64>> {
    fn from(Domain { center, half }: Domain) -> Self { span(center, centered(half)) }
}

#[derive_where(Debug)]
pub struct Evaluation<'caller> {
    pub batch: NonZero<usize>,
    #[derive_where(skip)]
    pub threads: Option<&'caller ThreadPool> = Some(&ThreadPool::Global),
    pub vars: Option<&'caller ShapeVars<f32>> = None,
    #[derive_where(skip)]
    pub cancel: Option<CancelToken> = None,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum ImplicitError {
    #[error(transparent)]
    Evaluation(#[from] ShapeBulkEvalError),
    #[error("field not finite at point {index}")]
    NotFinite { index: usize },
    #[error("field singular in cell from {} through {}", .cell.start, .cell.last)]
    Singular { cell: RangeInclusive<Point3<f64>> },
    #[error("cell size {size} resolves no octree over half extent {extent}")]
    Resolution { size: f64, extent: f32 },
    #[error("evaluation cancelled")]
    Cancelled,
    #[error("{vertices} vertices exceed u32 triangle mesh indices")]
    Capacity { vertices: usize, source: TryFromIntError },
    #[error(transparent)]
    Mesh(#[from] TriMeshBuilderError),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn place(field: &Field, pose: Isometry3<f64>) -> Field { Field { origin: pose * field.origin, tree: field.tree.remap_affine(nalgebra::convert(pose.rotation.inverse())) } }

pub fn sample<S>(shape: &Shape, evaluation: &Evaluation<'_>, points: impl IntoIterator<Item: Borrow<Point3<f64>>>) -> Result<Vec<S>, ImplicitError>
where S: Sample {
    evaluate(shape, evaluation, &bind(shape, evaluation, shape.origin, None), points.into_iter().map(|point| local(shape.origin, *point.borrow())))
}

pub fn project(
    shape: &Shape,
    evaluation: &Evaluation<'_>,
    tolerance: f64,
    iterations: NonZero<u32>,
    points: impl IntoIterator<Item: Borrow<Point3<f64>>>,
) -> Result<Vec<Option<Point3<f64>>>, ImplicitError> {
    fn active<S>(shape: &Shape, evaluation: &Evaluation<'_>, vars: &ShapeVars<f32>, pending: &[(usize, Point3<f64>)]) -> Result<Vec<S>, ImplicitError>
    where S: Sample {
        evaluate(shape, evaluation, vars, pending.iter().map(|&(_, point)| local(shape.origin, point))).map_err(|error| match error {
            ImplicitError::NotFinite { index } => ImplicitError::NotFinite { index: pending[index].0 },
            other => other,
        })
    }

    let vars = bind(shape, evaluation, shape.origin, None);
    let advance = |point: &mut Point3<f64>, (value, gradient): (f64, Vector3<f64>)| match value.abs() {
        magnitude if magnitude <= tolerance => Some(*point),
        _ => {
            *point -= newton_displacement(value, gradient).unwrap_or_default();
            None
        }
    };
    let mut pending = points.into_iter().map(|point| *point.borrow()).enumerate().collect_vec();
    let mut projected = vec![None; pending.len()];
    (0..iterations.get())
        .try_for_each(|_| {
            let samples = (!pending.is_empty()).then(|| active::<(f64, Vector3<f64>)>(shape, evaluation, &vars, &pending)).transpose();
            match samples {
                Err(error) => ControlFlow::Break(Err(error)),
                Ok(None) => ControlFlow::Break(Ok(())),
                Ok(Some(samples)) => {
                    iter::zip(&mut pending, samples).for_each(|((index, point), sample)| projected[*index] = advance(point, sample));
                    pending.retain(|&(index, _)| projected[index].is_none());
                    ControlFlow::Continue(())
                }
            }
        })
        .break_value()
        .transpose()?;
    let samples = active::<f64>(shape, evaluation, &vars, &pending)?;
    iter::zip(pending, samples).for_each(|((index, point), value)| projected[index] = (value.abs() <= tolerance).then_some(point));
    Ok(projected)
}

fn newton_displacement(value: f64, gradient: Vector3<f64>) -> Option<Vector3<f64>> {
    let squared = gradient.norm_squared();
    (squared > 0.0).then(|| gradient * (value / squared))
}

pub fn classify(shape: &Shape, evaluation: &Evaluation<'_>, domain: Domain) -> Result<Classification, ImplicitError> {
    interval(&mut ShapeTracingEval::default(), shape, &bind(shape, evaluation, domain.center, None), centered(domain.half)).map(Classification::from)
}

pub fn bounds(shape: &Shape, evaluation: &Evaluation<'_>, size: f64, search: Domain) -> Result<Option<Domain>, ImplicitError> {
    let vars = bind(shape, evaluation, search.center, None);
    let mut evaluator = ShapeTracingEval::default();
    subdivide(evaluation.cancel.as_ref(), depth(search.half.max(), size)?, centered(search.half), None, &mut |enclosed: Option<RangeInclusive<Vector3<f32>>>, cell, leaf| {
        let classification = enclosed
            .is_none_or(|bounds| (cell.start - bounds.start).min() < 0.0 || (bounds.last - cell.last).min() < 0.0)
            .then(|| interval(&mut evaluator, shape, &vars, cell).map(Classification::from))
            .transpose()?;
        Ok(match (classification, leaf) {
            (None | Some(Classification::Inside | Classification::Outside), _) => ControlFlow::Break(enclosed),
            (Some(Classification::Straddling), true) =>
                ControlFlow::Break(Some(enclosed.map_or(cell, |bounds| RangeInclusive { start: bounds.start.inf(&cell.start), last: bounds.last.sup(&cell.last) }))),
            (Some(Classification::Straddling), false) => ControlFlow::Continue(enclosed),
        })
    })
    .map(|enclosed| enclosed.and_then(|cell| Domain::new(span(search.center, cell))))
}

fn bind(shape: &Shape, evaluation: &Evaluation<'_>, center: Point3<f64>, half: Option<Vector3<f32>>) -> ShapeVars<f32> {
    let mut bound = ShapeVars::new();
    evaluation
        .vars
        .into_iter()
        .flatten()
        .map(|(&index, &value)| (index, value))
        .chain(
            iter::zip(shape.bounds_vars, iter::chain(&local(shape.origin, center), &half.unwrap_or_else(|| Vector3::repeat(f32::INFINITY))).copied())
                .filter_map(|(var, value)| var.index().map(|index| (index, value))),
        )
        .for_each(|(index, value)| {
            bound.insert(index, value);
        });
    bound
}

fn evaluate<S>(shape: &Shape, evaluation: &Evaluation<'_>, vars: &ShapeVars<f32>, positions: impl IntoIterator<Item = Vector3<f32>>) -> Result<Vec<S>, ImplicitError>
where S: Sample {
    let positions = positions
        .into_iter()
        .enumerate()
        .map(|(index, position)| position.iter().copied().all(f32::is_finite).then_some(position).ok_or(ImplicitError::NotFinite { index }))
        .collect::<Result<Vec<_>, _>>()?;
    let size = evaluation.batch.get();
    let scratch = || (ShapeBulkEval::<S::Eval>::default(), <[Vec<_>; 3]>::default());
    let batch = |(evaluator, axes): &mut (ShapeBulkEval<S::Eval>, [Vec<_>; 3]), (chunk, (points, output)): (usize, (&[Vector3<f32>], &mut [S]))| -> Result<(), ImplicitError> {
        cancellation_point(evaluation.cancel.as_ref())?;
        axes.iter_mut().for_each(|axis| {
            axis.clear();
            axis.reserve(points.len());
        });
        let [xs, ys, zs] = axes;
        points.iter().copied().map(S::seed).for_each(|[x, y, z]| {
            xs.push(x);
            ys.push(y);
            zs.push(z);
        });
        let values = evaluator.eval_with_vars(S::tape(shape), xs, ys, zs, vars)?;
        iter::zip(output, values.iter().copied()).zip(chunk * size..).try_for_each(|((sample, value), index)| {
            *sample = S::widen(value).ok_or(ImplicitError::NotFinite { index })?;
            Ok(())
        })
    };
    let mut output = iter::repeat_with(S::default).take(positions.len()).collect::<Vec<_>>();
    match evaluation.threads {
        None => {
            let mut state = scratch();
            iter::zip(positions.chunks(size), output.chunks_mut(size)).enumerate().try_for_each(|chunk| batch(&mut state, chunk))
        }
        Some(pool) => pool.run(|| positions.par_chunks(size).zip(output.par_chunks_mut(size)).enumerate().try_for_each_init(scratch, batch)),
    }?;
    Ok(output)
}

fn cancellation_point(cancel: Option<&CancelToken>) -> Result<(), ImplicitError> { cancel.is_none_or(|token| !token.is_cancelled()).ok_or(ImplicitError::Cancelled) }

fn interval(evaluator: &mut ShapeTracingEval<JitIntervalEval>, shape: &Shape, vars: &ShapeVars<f32>, RangeInclusive { start, last }: RangeInclusive<Vector3<f32>>) -> Result<Interval, ImplicitError> {
    let tape = shape.interval.get_or_init(|| shape.jit.ez_interval_tape());
    evaluator
        .eval_with_vars(tape, Interval::new(start.x, last.x), Interval::new(start.y, last.y), Interval::new(start.z, last.z), vars)
        .map(|(enclosure, _)| enclosure)
        .map_err(|ShapeTracingEvalError::MissingVar(source)| ImplicitError::from(ShapeBulkEvalError::from(source)))
}

fn subdivide<A>(
    cancel: Option<&CancelToken>,
    depth: u8,
    cell: RangeInclusive<Vector3<f32>>,
    state: A,
    visit: &mut impl FnMut(A, RangeInclusive<Vector3<f32>>, bool) -> Result<ControlFlow<A, A>, ImplicitError>,
) -> Result<A, ImplicitError> {
    let children = |RangeInclusive { start, last }: RangeInclusive<Vector3<f32>>| {
        let middle = start.zip_map(&last, f32::midpoint);
        let halves = [(start, middle), (middle, last)];
        iproduct!(halves, halves, halves).map(|((xl, xu), (yl, yu), (zl, zu))| RangeInclusive { start: Vector3::new(xl.x, yl.y, zl.z), last: Vector3::new(xu.x, yu.y, zu.z) })
    };
    cancellation_point(cancel)?;
    match (visit(state, cell, depth == 0)?, depth.checked_sub(1)) {
        (flow, None) | (flow @ ControlFlow::Break(_), Some(_)) => Ok(flow.into_value()),
        (ControlFlow::Continue(state), Some(next)) => children(cell).try_fold(state, |visited, child| subdivide(cancel, next, child, visited, visit)),
    }
}

fn depth(extent: f32, size: f64) -> Result<u8, ImplicitError> {
    const DEEPEST: u8 = usize::MAX.ilog(8).strict_cast::<u8>();
    let ratio = 2.0 * f64::from(extent) / size;
    (ratio > 0.0).then(|| ratio.log2().ceil().max(1.0)).and_then(f64::to_int_checked::<u8>).filter(|&levels| levels <= DEEPEST).ok_or(ImplicitError::Resolution { size, extent })
}

fn local(origin: Point3<f64>, point: Point3<f64>) -> Vector3<f32> { (point - origin).cast::<f32>() }

fn world(origin: Point3<f64>, position: Vector3<f32>) -> Point3<f64> { origin + position.cast::<f64>() }

fn centered(half: Vector3<f32>) -> RangeInclusive<Vector3<f32>> { RangeInclusive { start: -half, last: half } }

fn span(origin: Point3<f64>, RangeInclusive { start, last }: RangeInclusive<Vector3<f32>>) -> RangeInclusive<Point3<f64>> { RangeInclusive { start: world(origin, start), last: world(origin, last) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod expressions;
pub mod meshing;
