use core::panic::Location;

use kurbo::Shape as _;
use nalgebra::{Isometry3, Orthographic3, Point2, Point3, Translation3, UnitQuaternion, Vector3, convert};
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_drawing::views::{Body, Class, Edge, EdgeKind, Face, Projection, View};
use rasm_drawing::{Deflection, Visibility};
use rasm_mesh::{Extrusion, Solid};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;
use uom::si::f64::Angle;

use super::Failure;

// --- [MODULES] -------------------------------------------------------------------------

mod faces;
mod hlr;
mod projections;
mod sections;
mod shadows;

// --- [VALUES] --------------------------------------------------------------------------

const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-3);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn body_area(faces: &[Face], body: usize) -> f64 { faces.iter().filter(|face| face.body == body).map(|face| face.region.area().abs()).sum() }

fn class_length(edges: &[Edge], kind: EdgeKind, visibility: Visibility) -> f64 {
    edges.iter().filter(|edge| edge.class == Class { kind, visibility }).map(|edge| edge.path.perimeter(super::TOLERANCE.get())).sum()
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn view<const N: usize>(eye: Isometry3<f64>, projection: Projection, bodies: [Body; N], tolerance: StrictlyPositiveFinite) -> Result<View, Failure> {
    View::new(eye, projection, bodies, Deflection::try_new(Angle::new::<radian>(0.35))?, tolerance, None).map_err(Failure::from)
}

fn occlusion_view(sheet: TriMesh) -> Result<View, Failure> {
    let cube = box_solid([-0.5, -0.5, 0.0], [1.0; 3])?;
    let eye = Isometry3::look_at_rh(&Point3::new(0.0, 0.0, 5.0), &Point3::origin(), &Vector3::y());
    view(eye, square_projection(2.0, 2.0, 10.0), [Body::Surface(sheet), Body::Solid(cube)], as_const!(StrictlyPositiveFinite, 0.05))
}

fn square_projection(half_extent: f64, near: f64, far: f64) -> Projection { Projection::Parallel { volume: Orthographic3::new(-half_extent, half_extent, -half_extent, half_extent, near, far), .. } }

fn quad_surface(corners: [[f64; 3]; 4]) -> Result<TriMesh, Failure> { TriMesh::new(Vec::from(corners.map(Vector::from)), vec![[0, 1, 2], [0, 2, 3]]).map_err(Failure::from) }

fn unit_cube() -> Result<Solid, Failure> { box_solid([0.0; 3], [1.0; 3]) }

fn box_solid(origin: [f64; 3], [width, depth, height]: [f64; 3]) -> Result<Solid, Failure> {
    let profile = [(0.0, 0.0), (width, 0.0), (width, depth), (0.0, depth)].map(|(x, y)| Point2::new(x, y));
    move_solid(&extruded(profile, height)?, Isometry3::from(origin))
}

#[track_caller]
fn extruded(profile: impl IntoIterator<Item = Point2<f64>>, height: f64) -> Result<Solid, Failure> {
    Solid::extrude([profile], height, Extrusion { .. }, None)?.ok_or(Failure::Missing(Location::caller()))
}

fn rigid_motion(shift: [f64; 3], axis: [f64; 3]) -> Isometry3<f64> { Isometry3::from_parts(Translation3::from(shift), UnitQuaternion::from_scaled_axis(Vector3::from(axis))) }

#[track_caller]
fn move_solid(solid: &Solid, movement: Isometry3<f64>) -> Result<Solid, Failure> { solid.transform(&convert(movement), None)?.ok_or(Failure::Missing(Location::caller())) }
