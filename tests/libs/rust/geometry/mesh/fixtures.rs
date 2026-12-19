use core::panic::Location;

use nalgebra::{Affine3, Point2, Translation3};
use rasm_mesh::{Extrusion, Solid};

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn rectangle([x, y]: [f64; 2], [width, depth]: [f64; 2]) -> [Point2<f64>; 4] { [Point2::new(x, y), Point2::new(x + width, y), Point2::new(x + width, y + depth), Point2::new(x, y + depth)] }

#[track_caller]
pub(super) fn cuboid([x, y, z]: [f64; 3], [width, depth, height]: [f64; 3]) -> Result<Solid, Failure> {
    let base = Solid::extrude([rectangle([0.0; 2], [width, depth])], height, Extrusion { .. }, None)?.ok_or(Location::caller())?;
    let placement = Affine3::from_matrix_unchecked(Translation3::new(x, y, z).to_homogeneous());
    base.transform(&placement, None)?.ok_or(Failure::Missing(Location::caller()))
}
