use core::fmt::{self, Display};

use itertools::Itertools as _;
use nalgebra::Point3;
use nonempty_collections::NEVec;
use parry3d_f64::shape::TriMesh;

use crate::Runner;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AllocationGate {
    Balanced,
    RayBatch,
}

// --- [ERRORS] --------------------------------------------------------------------------

pub(crate) struct Errors<E>(pub(crate) NEVec<E>);

impl<E: Display> Display for Errors<E> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "{}", self.0.iter().format("; ")) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn close(actual: f64, expected: f64, tolerance: f64) {
    assert!((actual - expected).abs() <= tolerance, "expected {expected}, got {actual}, tolerance {tolerance}");
}

pub(crate) fn surface_area(mesh: &TriMesh) -> f64 {
    mesh.indices()
        .iter()
        .map(|indices| {
            let [first, second, third] = indices.map(|index| Point3::from(mesh.vertices()[index as usize]));
            (second - first).cross(&(third - first)).norm() * 0.5
        })
        .sum()
}

pub(crate) fn closed_euler(mesh: &TriMesh) -> usize {
    let edges = mesh.indices().iter().flat_map(|&[first, second, third]| [(first, second), (second, third), (third, first)]).counts();
    assert!(edges.iter().all(|(&(first, second), &count)| first != second && count == 1 && edges.get(&(second, first)) == Some(&1)), "surface has unmatched or repeated directed edges");
    mesh.vertices().len() + mesh.indices().len() - edges.len() / 2
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod form;
mod implicit;
mod mesh;
mod planar;
mod proximity;

pub(crate) fn register(runner: &mut Runner) {
    mesh::register(runner);
    proximity::register(runner);
    planar::register(runner);
    implicit::register(runner);
    form::register(runner);
}
