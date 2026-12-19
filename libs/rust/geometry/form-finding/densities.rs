use core::iter;
use core::num::NonZero;

use faer::dyn_stack::{MemBuffer, MemStack};
use faer::sparse::linalg::LuError;
use faer::sparse::linalg::lu::{LuSymbolicParams, NumericLu, SymbolicLu, factorize_symbolic_lu};
use faer::sparse::{Pair, SparseColMatRef, SymbolicSparseColMat};
use faer::{Conj, MatMut, Par, Spec, get_global_parallelism};
use itertools::Itertools as _;
use nalgebra::{DVectorView, Point3};
use nonempty_collections::NEVec;

use crate::{Form, FormError, Input, Network, Node};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(super) struct Laplacian {
    pattern: SymbolicSparseColMat<usize>,
    analysis: SymbolicLu<usize>,
    slots: Vec<[Option<NonZero<usize>>; 4]>,
}

impl Laplacian {
    pub(super) fn new(ranks: &[Option<usize>], edges: &[[usize; 2]]) -> Result<Self, FormError> {
        let indices = |ends: [usize; 2]| {
            let [first, second] = ends.map(|node| ranks[node]);
            [first.zip(first), second.zip(second), first.zip(second), second.zip(first)]
        };
        let entries = edges.iter().copied().flat_map(indices).flatten().map(|(row, col)| Pair::new(row, col)).collect::<Vec<_>>();
        let free = ranks.iter().flatten().count();
        let (pattern, _) = SymbolicSparseColMat::try_new_from_indices(free, free, &entries)?;
        let analysis = factorize_symbolic_lu(pattern.as_ref(), LuSymbolicParams::default()).map_err(LuError::from)?;
        let slot = |(row, col)| {
            let offset = pattern.row_idx_of_col_raw(col).partition_point(|&entry| entry < row);
            NonZero::new(pattern.col_range(col).start + offset + 1)
        };
        let slots = edges.iter().copied().map(|edge| indices(edge).map(|index| index.and_then(slot))).collect();
        Ok(Self { pattern, analysis, slots })
    }
}

pub(super) struct Equations<'network> {
    network: &'network Network,
    values: Vec<f64>,
    numeric: NumericLu<usize, f64>,
    scratch: MemBuffer,
    rhs: Vec<[f64; 3]>,
    positions: Vec<Point3<f64>>,
    parallelism: Par,
}

impl<'network> Equations<'network> {
    pub(super) fn new(network: &'network Network) -> Result<Self, FormError> {
        let parallelism = get_global_parallelism();
        let Laplacian { pattern, analysis, .. } = &network.laplacian;
        let scratch =
            MemBuffer::try_new(analysis.factorize_numeric_lu_scratch::<f64>(parallelism, Spec::default()).or(analysis.solve_in_place_scratch::<f64>(3, parallelism))).map_err(LuError::from)?;
        Ok(Self { network, values: vec![0.0; pattern.compute_nnz()], numeric: NumericLu::new(), scratch, rhs: vec![[0.0; 3]; analysis.nrows()], positions: network.positions(), parallelism })
    }

    pub(super) fn solve(&mut self, density: impl Fn(usize) -> f64) -> Result<(&[Point3<f64>], &mut [[f64; 3]], impl FnOnce(&mut [[f64; 3]]) -> Result<(), FormError>), FormError> {
        let Self { network, values, numeric, scratch, rhs, positions, parallelism } = self;
        let Laplacian { pattern, analysis, slots } = &network.laplacian;
        let loads = network.nodes.iter().filter_map(|node| match node {
            Node::Support(_) => None,
            Node::Free { load, .. } => Some(load),
        });
        iter::zip(rhs.iter_mut(), loads).for_each(|(row, &load)| *row = load.into());
        values.fill(0.0);
        iter::zip(&network.edges, slots).enumerate().for_each(|(edge, (&[first, second], &slots))| {
            let weight = density(edge);
            iter::zip(slots, [weight, weight, -weight, -weight]).for_each(|(slot, value)| slot.into_iter().for_each(|slot| values[slot.get() - 1] += value));
            let anchor = match (network.ranks[first], network.ranks[second]) {
                (Some(row), None) => Some((row, second)),
                (None, Some(row)) => Some((row, first)),
                _ => None,
            };
            anchor.into_iter().for_each(|(row, node)| {
                iter::zip(&mut rhs[row], positions[node].iter()).for_each(|(load, &coordinate)| *load = weight.mul_add(coordinate, *load));
            });
        });
        let factor = analysis.factorize_numeric_lu(numeric, SparseColMatRef::new(pattern.as_ref(), values), *parallelism, MemStack::new(scratch), Spec::default()).map_err(|error| match error {
            LuError::SymbolicSingular { .. } => FormError::Singular,
            LuError::Generic(_) => FormError::Factorization(error),
        })?;
        let mut backsolve = move |columns: &mut [[f64; 3]]| {
            factor.solve_in_place_with_conj(Conj::No, MatMut::from_row_major_slice_mut(columns.as_flattened_mut(), analysis.nrows(), 3), *parallelism, MemStack::new(scratch));
            columns.iter().flatten().all(|value| value.is_finite()).ok_or(FormError::Singular)
        };
        backsolve(rhs)?;
        iter::zip(network.ranks.iter().positions(Option::is_some), rhs.iter()).for_each(|(node, &row)| positions[node] = row.into());
        Ok((positions, rhs, backsolve))
    }

    pub(super) fn form(mut self, density: impl Fn(usize) -> f64) -> Result<Form, FormError> {
        self.solve(&density).map(drop)?;
        let mut form = Form::new(self.positions, self.network.edges.len());
        self.network.balance(&mut form, |edge, span, length| {
            let weight = density(edge);
            (weight * length, weight * span)
        });
        Ok(form)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn equilibrium(network: &Network, densities: DVectorView<'_, f64>) -> Result<Form, NEVec<FormError>> {
    let densities = densities.as_slice();
    network.edge_input(Input::Densities, densities.len(), densities.iter().positions(|density| !density.is_finite()))?;
    Ok(Equations::new(network)?.form(|edge| densities[edge])?)
}
