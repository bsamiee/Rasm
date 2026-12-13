use cavalier_contours::polyline::PlineSource as _;
use nalgebra::Point2;
use rasm_planar_geometry::{Closure, PlanarError, Polyline, Region};
use typed_floats::tf64::StrictlyPositiveFinite;
use typed_floats::{InvalidNumber, as_const};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(crate) enum Missing {
    NearestSite,
    WrappedSlice,
    ClearanceToWall,
    ReversedInterval,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const EPSILON: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-7);

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum Failure {
    #[error(transparent)]
    Planar(#[from] PlanarError),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn total_length<const C: Closure>(poly: &Polyline<C>) -> f64 { *poly.lengths.last() }

pub(crate) fn rect(min_x: f64, min_y: f64, max_x: f64, max_y: f64, eps: StrictlyPositiveFinite) -> Result<Polyline<{ Closure::Closed }>, Failure> {
    Ok(Polyline::new([(Point2::new(min_x, min_y), 0.0), (Point2::new(max_x, min_y), 0.0), (Point2::new(max_x, max_y), 0.0), (Point2::new(min_x, max_y), 0.0)], eps)?)
}

pub(crate) fn circle(center: Point2<f64>, radius: f64, eps: StrictlyPositiveFinite) -> Result<Polyline<{ Closure::Closed }>, Failure> {
    Ok(Polyline::new([(Point2::new(center.x - radius, center.y), 1.0), (Point2::new(center.x + radius, center.y), 1.0)], eps)?)
}

pub(crate) fn region_area(region: &Region) -> f64 {
    let shape = &region.shape;
    let positive: f64 = shape.ccw_plines.iter().map(|ring| ring.polyline.area()).sum();
    let negative: f64 = shape.cw_plines.iter().map(|ring| ring.polyline.area()).sum();
    positive + negative
}
