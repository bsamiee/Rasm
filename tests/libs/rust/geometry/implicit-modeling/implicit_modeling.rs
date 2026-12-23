#![feature(array_try_map, default_field_values)]

use core::panic::Location;
use core::range::RangeInclusive;

use fidget::context::Tree;
use fidget::render::CancelToken;
use nalgebra::{Point3, Vector3};
use rasm_implicit_modeling::{Domain, Evaluation, Field, Shape};

use crate::errors::Failure;

// --- [MODULES] -------------------------------------------------------------------------

mod errors;
mod evaluation;
mod lattices;
mod meshing;

// --- [FIXTURES] ------------------------------------------------------------------------

fn at_origin(tree: Tree) -> Shape { Shape::from(Field { origin: Point3::origin(), tree }) }

fn sphere_tree(radius: f32) -> Tree {
    let (x, y, z) = Tree::axes();
    (x.square() + y.square() + z.square()).sqrt() - radius
}

#[track_caller]
fn centered_domain(center: Point3<f64>, half: Vector3<f64>) -> Result<Domain, Failure> {
    Domain::new(RangeInclusive { start: center - half, last: center + half }).ok_or(Failure::Missing(Location::caller()))
}

fn cancelled(mut evaluation: Evaluation<'_>) -> Evaluation<'_> {
    let token = CancelToken::new();
    token.cancel();
    evaluation.cancel = Some(token);
    evaluation
}
