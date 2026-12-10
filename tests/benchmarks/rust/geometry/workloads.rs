use core::hash::Hasher as _;

use itertools::Itertools as _;
use nalgebra::Point3;
use parry3d_f64::shape::TriMesh;
use rasm_bench::Xxh3Default;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AllocationGate {
    Balanced,
    RayBatch,
}

pub(crate) trait Runner {
    fn case<P, W, V, T>(&mut self, name: String, gate: AllocationGate, prepare: P)
    where
        P: Fn() -> (W, V) + 'static,
        W: Fn() -> T + 'static,
        V: Fn(&T) -> u64 + 'static,
        T: 'static;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn digest(values: impl IntoIterator<Item = u64>) -> u64 {
    let mut hash = Xxh3Default::new();
    for value in values {
        hash.write(&value.to_le_bytes());
    }
    hash.finish()
}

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

pub(crate) fn register(runner: &mut impl Runner) {
    mesh::register(runner);
    proximity::register(runner);
    planar::register(runner);
    implicit::register(runner);
    form::register(runner);
}
