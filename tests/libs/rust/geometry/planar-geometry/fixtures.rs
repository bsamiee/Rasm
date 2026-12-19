use nalgebra::Point2;
use rasm_planar_geometry::paths::{Closure, Polyline};
use rasm_planar_geometry::{PlanarError, Region};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const EPSILON: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-7);

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn linear<const CLOSURE: Closure>(points: impl IntoIterator<Item = (f64, f64)>, tolerance: StrictlyPositiveFinite) -> Result<Polyline<CLOSURE>, PlanarError> {
    Polyline::new(points.into_iter().map(|(x, y)| (Point2::new(x, y), 0.0)), tolerance)
}

pub(crate) fn rect(min_x: f64, min_y: f64, max_x: f64, max_y: f64) -> Result<Polyline<{ Closure::Closed }>, PlanarError> {
    linear([(min_x, min_y), (max_x, min_y), (max_x, max_y), (min_x, max_y)], EPSILON)
}

pub(crate) fn circle(center: Point2<f64>, radius: f64) -> Result<Polyline<{ Closure::Closed }>, PlanarError> {
    Polyline::new([-radius, radius].map(|offset| (Point2::new(center.x + offset, center.y), 1.0)), EPSILON)
}

pub(crate) fn island_in_moat() -> Result<Region, PlanarError> {
    let [outer, moat, island] = [10.0, 6.0, 2.0].try_map(|radius: f64| rect(-radius, -radius, radius, radius))?;
    Region::new([(outer, Some(moat)), (island, None)], EPSILON)
}
