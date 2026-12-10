use cavalier_contours::polyline::PlineSource as _;
use nalgebra::Point2;
use rasm_planar_geometry::{Closure, PlanarError, Polyline, Region};
use typed_floats::InvalidNumber;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Planar(#[from] PlanarError),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error("missing expected {0}")]
    Missing(&'static str),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tol(value: f64) -> Result<StrictlyPositiveFinite, Failure> { Ok(StrictlyPositiveFinite::try_from(value)?) }

fn rect(min_x: f64, min_y: f64, max_x: f64, max_y: f64, eps: StrictlyPositiveFinite) -> Result<Polyline<{ Closure::Closed }>, Failure> {
    Ok(Polyline::new(
        [(Point2::new(min_x, min_y), 0.0), (Point2::new(max_x, min_y), 0.0), (Point2::new(max_x, max_y), 0.0), (Point2::new(min_x, max_y), 0.0)],
        eps,
    )?)
}

fn circle(center: Point2<f64>, radius: f64, eps: StrictlyPositiveFinite) -> Result<Polyline<{ Closure::Closed }>, Failure> {
    Ok(Polyline::new([(Point2::new(center.x - radius, center.y), 1.0), (Point2::new(center.x + radius, center.y), 1.0)], eps)?)
}

fn region_area(region: &Region) -> f64 {
    let shape = region.as_ref();
    let positive: f64 = shape.ccw_plines.iter().map(|ring| ring.polyline.area()).sum();
    let negative: f64 = shape.cw_plines.iter().map(|ring| ring.polyline.area()).sum();
    positive + negative
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod offsets;
mod paths;
mod polylines;
mod regions;
mod triangulation;
mod voronoi;
