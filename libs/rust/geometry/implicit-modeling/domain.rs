use core::ops::ControlFlow;
use core::range::RangeInclusive;

use fidget::types::Interval;
use nalgebra::Point3;
use parry3d_f64::bounding_volume::{Aabb, BoundingVolume as _};
use parry3d_f64::math::Vector;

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

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Domain(Aabb);

impl Domain {
    #[must_use]
    pub fn new(RangeInclusive { start, last }: RangeInclusive<Point3<f64>>) -> Option<Self> {
        let bounds = Aabb::new(Vector::from(start), Vector::from(last));
        bounds
            .half_extents()
            .to_array()
            .into_iter()
            .all(|extent| {
                let narrow = extent.cast::<f32>();
                narrow.is_normal() && narrow > 0.0
            })
            .then_some(Self(bounds))
    }

    pub(super) fn center(self) -> Point3<f64> { Point3::from(self.0.center()) }

    pub(super) fn half(self) -> Vector { self.0.half_extents() }

    pub(super) fn depth(self, size: f64) -> Result<u8, ImplicitError> {
        (self.0.extents().max_element() / size)
            .log2()
            .ceil()
            .max(1.0)
            .to_int_checked::<u8>()
            .filter(|&levels| size.is_finite() && size > 0.0 && u32::from(levels) <= usize::MAX.ilog(8))
            .ok_or(ImplicitError::Resolution { size, extent: self.half().max_element().cast::<f32>() })
    }

    pub(super) fn world(self, cell: Aabb) -> RangeInclusive<Point3<f64>> {
        let center = self.0.center();
        RangeInclusive { start: Point3::from(center + cell.mins), last: Point3::from(center + cell.maxs) }
    }
}

impl From<Domain> for RangeInclusive<Point3<f64>> {
    fn from(Domain(bounds): Domain) -> Self { Self { start: bounds.mins.into(), last: bounds.maxs.into() } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn classify(shape: &Shape, evaluation: &Evaluation<'_>, domain: Domain) -> Result<Classification, ImplicitError> {
    evaluation.poll()?;
    shape.trace(evaluation.vars, domain.center() - shape.origin)(Aabb::from_half_extents(Vector::ZERO, domain.half())).map(Classification::from)
}

pub fn bounds(shape: &Shape, evaluation: &Evaluation<'_>, size: f64, search: Domain) -> Result<Option<Domain>, ImplicitError> {
    let mut trace = shape.trace(evaluation.vars, search.center() - shape.origin);
    let root = Aabb::from_half_extents(Vector::ZERO, search.half());
    subdivide(evaluation, search.depth(size)?, root, None, &mut |enclosed: Option<Aabb>, cell, remaining| {
        Ok(match remaining {
            _ if enclosed.is_some_and(|bounds| bounds.contains(&cell)) || Classification::from(trace(cell)?) != Classification::Straddling => ControlFlow::Break(enclosed),
            Some(_) => ControlFlow::Continue(enclosed),
            None => ControlFlow::Break(Some(enclosed.map_or(cell, |known| known.merged(&cell)))),
        })
    })
    .map(|enclosed| enclosed.and_then(|cell| Domain::new(search.world(cell))))
}

pub(super) fn subdivide<A>(
    evaluation: &Evaluation<'_>,
    depth: u8,
    cell: Aabb,
    state: A,
    visit: &mut impl FnMut(A, Aabb, Option<u8>) -> Result<ControlFlow<A, A>, ImplicitError>,
) -> Result<A, ImplicitError> {
    evaluation.poll()?;
    let remaining = depth.checked_sub(1);
    match (visit(state, cell, remaining)?, remaining) {
        (ControlFlow::Continue(state), Some(next)) => cell.split_at_center().into_iter().try_fold(state, |visited, child| subdivide(evaluation, next, child, visited, visit)),
        (flow, _) => Ok(flow.into_value()),
    }
}
