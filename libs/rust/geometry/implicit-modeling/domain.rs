use core::ops::ControlFlow;
use core::range::RangeInclusive;

use fidget::shape::ShapeTracingEval;
use fidget::types::Interval;
use itertools::iproduct;
use nalgebra::{Point3, Vector3};

use crate::{Evaluation, ImplicitError, Shape};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Classification {
    Inside,
    Straddling,
    Outside,
}

impl From<Interval> for Classification {
    fn from(value: Interval) -> Self {
        match value {
            interval if interval.upper() < 0.0 => Self::Inside,
            interval if interval.lower() > 0.0 => Self::Outside,
            _ => Self::Straddling,
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Domain {
    pub(super) center: Point3<f64>,
    pub(super) half: Vector3<f32>,
}

impl Domain {
    #[must_use]
    pub fn new(RangeInclusive { start, last }: RangeInclusive<Point3<f64>>) -> Option<Self> {
        let half = (last - start) / 2.0;
        let narrow = half.cast::<f32>();
        narrow.iter().all(|&extent| extent.is_normal() && extent > 0.0).then_some(Self { center: start + half, half: narrow })
    }

    pub(super) fn depth(self, size: f64) -> Result<u8, ImplicitError> {
        let extent = self.half.max();
        let ratio = 2.0 * f64::from(extent) / size;
        (ratio > 0.0)
            .then(|| ratio.log2().ceil().max(1.0))
            .and_then(f64::to_int_checked::<u8>)
            .filter(|&levels| u32::from(levels) <= usize::MAX.ilog(8))
            .ok_or(ImplicitError::Resolution { size, extent })
    }

    pub(super) fn world(self, RangeInclusive { start, last }: RangeInclusive<Vector3<f32>>) -> RangeInclusive<Point3<f64>> {
        RangeInclusive { start: self.center + start.cast::<f64>(), last: self.center + last.cast::<f64>() }
    }
}

impl From<Domain> for RangeInclusive<Point3<f64>> {
    fn from(value: Domain) -> Self { value.world(RangeInclusive { start: -value.half, last: value.half }) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn classify(shape: &Shape, evaluation: &Evaluation<'_>, domain: Domain) -> Result<Classification, ImplicitError> {
    evaluation.poll()?;
    shape.interval(&mut ShapeTracingEval::default(), &shape.bind(evaluation, domain.center, None), RangeInclusive { start: -domain.half, last: domain.half }).map(Classification::from)
}

pub fn bounds(shape: &Shape, evaluation: &Evaluation<'_>, size: f64, search: Domain) -> Result<Option<Domain>, ImplicitError> {
    let mut evaluator = ShapeTracingEval::default();
    let vars = shape.bind(evaluation, search.center, None);
    let root = RangeInclusive { start: -search.half, last: search.half };
    subdivide(evaluation, search.depth(size)?, root, None, &mut |enclosed, cell, remaining| {
        let classification = enclosed
            .is_none_or(|bounds: RangeInclusive<Vector3<f32>>| (cell.start - bounds.start).min() < 0.0 || (bounds.last - cell.last).min() < 0.0)
            .then(|| shape.interval(&mut evaluator, &vars, cell).map(Classification::from))
            .transpose()?;
        Ok(match (classification, remaining) {
            (Some(Classification::Straddling), Some(_)) => ControlFlow::Continue(enclosed),
            (Some(Classification::Straddling), None) =>
                ControlFlow::Break(Some(enclosed.map_or(cell, |bounds| RangeInclusive { start: bounds.start.inf(&cell.start), last: bounds.last.sup(&cell.last) }))),
            (None | Some(Classification::Inside | Classification::Outside), _) => ControlFlow::Break(enclosed),
        })
    })
    .map(|enclosed| enclosed.and_then(|cell| Domain::new(search.world(cell))))
}

pub(super) fn subdivide<A>(
    evaluation: &Evaluation<'_>,
    depth: u8,
    cell: RangeInclusive<Vector3<f32>>,
    state: A,
    visit: &mut impl FnMut(A, RangeInclusive<Vector3<f32>>, Option<u8>) -> Result<ControlFlow<A, A>, ImplicitError>,
) -> Result<A, ImplicitError> {
    evaluation.poll()?;
    let remaining = depth.checked_sub(1);
    match (visit(state, cell, remaining)?, remaining) {
        (ControlFlow::Continue(state), Some(next)) => {
            let RangeInclusive { start, last } = cell;
            let middle = start.zip_map(&last, f32::midpoint);
            let halves = [(start, middle), (middle, last)];
            iproduct!(halves, halves, halves)
                .map(|((xl, xu), (yl, yu), (zl, zu))| RangeInclusive { start: Vector3::new(xl.x, yl.y, zl.z), last: Vector3::new(xu.x, yu.y, zu.z) })
                .try_fold(state, |visited, child| subdivide(evaluation, next, child, visited, visit))
        }
        (flow, _) => Ok(flow.into_value()),
    }
}
