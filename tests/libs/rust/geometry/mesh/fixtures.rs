use core::panic::Location;

use nalgebra::{Point2, Translation3};
use rasm_mesh::measures::measure;
use rasm_mesh::{Extrusion, Solid};

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn volume(solid: &Solid) -> f64 { measure(solid).mass_properties.mass() }

// --- [FIXTURES] ------------------------------------------------------------------------

#[track_caller]
pub(super) fn cuboid(origin: [f64; 3], [width, depth, height]: [f64; 3]) -> Result<Solid, Failure> {
    let base = Solid::extrude([rectangle([0.0; 2], [width, depth])], height, Extrusion { .. }, None)?.ok_or(Location::caller())?;
    match origin {
        [0.0, 0.0, 0.0] => Ok(base),
        origin => base.transform(&nalgebra::convert(Translation3::from(origin)), None)?.ok_or(Failure::Missing(Location::caller())),
    }
}

pub(super) fn rectangle([x, y]: [f64; 2], [width, depth]: [f64; 2]) -> [Point2<f64>; 4] { [Point2::new(x, y), Point2::new(x + width, y), Point2::new(x + width, y + depth), Point2::new(x, y + depth)] }
