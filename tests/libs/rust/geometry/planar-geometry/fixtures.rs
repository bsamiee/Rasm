use cavalier_contours::polyline::PlineSource as _;
use nalgebra::Point2;
use nonempty_collections::NEVec;
use rasm_planar_geometry::{Closure, PlanarError, Polyline, Region};
use typed_floats::InvalidNumber;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(crate) enum Missing {
    NearestSite,
    WrappedSlice,
    ClearanceToWall,
    ReversedInterval,
}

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

pub(crate) fn tol(value: f64) -> Result<StrictlyPositiveFinite, Failure> { Ok(StrictlyPositiveFinite::try_from(value)?) }

pub(crate) fn total_length<const C: Closure>(poly: &Polyline<C>) -> f64 {
    let lengths: &NEVec<f64> = poly.as_ref();
    *lengths.last()
}

pub(crate) fn rect(min_x: f64, min_y: f64, max_x: f64, max_y: f64, eps: StrictlyPositiveFinite) -> Result<Polyline<{ Closure::Closed }>, Failure> {
    Ok(Polyline::new([(Point2::new(min_x, min_y), 0.0), (Point2::new(max_x, min_y), 0.0), (Point2::new(max_x, max_y), 0.0), (Point2::new(min_x, max_y), 0.0)], eps)?)
}

pub(crate) fn circle(center: Point2<f64>, radius: f64, eps: StrictlyPositiveFinite) -> Result<Polyline<{ Closure::Closed }>, Failure> {
    Ok(Polyline::new([(Point2::new(center.x - radius, center.y), 1.0), (Point2::new(center.x + radius, center.y), 1.0)], eps)?)
}

pub(crate) fn region_area(region: &Region) -> f64 {
    let shape = region.as_ref();
    let positive: f64 = shape.ccw_plines.iter().map(|ring| ring.polyline.area()).sum();
    let negative: f64 = shape.cw_plines.iter().map(|ring| ring.polyline.area()).sum();
    positive + negative
}
