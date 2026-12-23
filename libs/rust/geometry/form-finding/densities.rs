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

use crate::{Form, FormError, Input, Network};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
enum Stencil {
    Interior { diagonal: [usize; 2], off_diagonal: [usize; 2] },
    Boundary { diagonal: usize, row: usize, support: usize },
    Supported,
}

#[derive(Debug)]
pub(super) struct Laplacian {
    pattern: SymbolicSparseColMat<usize>,
    analysis: SymbolicLu<usize>,
    stencils: Vec<Stencil>,
}

impl Laplacian {
    pub(super) fn new(ranks: &[Option<NonZero<usize>>], free: usize, edges: &[[usize; 2]]) -> Result<Self, FormError> {
        let rows = |ends: [usize; 2]| ends.map(|node| ranks[node].map(|rank| rank.get() - 1));
        let entries = edges
            .iter()
            .copied()
            .flat_map(|ends| {
                let [first, second] = rows(ends);
                [first.zip(first), second.zip(second), first.zip(second), second.zip(first)].into_iter().flatten().map(|(row, col)| Pair::new(row, col))
            })
            .collect::<Vec<_>>();
        let (pattern, _) = SymbolicSparseColMat::try_new_from_indices(free, free, &entries)?;
        drop(entries);

        let analysis = factorize_symbolic_lu(pattern.as_ref(), LuSymbolicParams::default()).map_err(LuError::from)?;

        let slot = |row, col| pattern.col_range(col).start + pattern.row_idx_of_col_raw(col).partition_point(|&entry| entry < row);
        let stencils = edges
            .iter()
            .copied()
            .map(|ends| match (ends, rows(ends)) {
                (_, [Some(first), Some(second)]) => Stencil::Interior { diagonal: [slot(first, first), slot(second, second)], off_diagonal: [slot(first, second), slot(second, first)] },
                ([_, support], [Some(row), None]) | ([support, _], [None, Some(row)]) => Stencil::Boundary { diagonal: slot(row, row), row, support },
                (_, [None, None]) => Stencil::Supported,
            })
            .collect();
        Ok(Self { pattern, analysis, stencils })
    }
}

#[derive(derive_more::Debug)]
pub struct Workspace<'network> {
    network: &'network Network,

    values: Vec<f64>,
    numeric: NumericLu<usize, f64>,
    #[debug(skip)]
    scratch: MemBuffer,

    rhs: Vec<[f64; 3]>,
    positions: Vec<Point3<f64>>,

    parallelism: Par,
}

impl<'network> Workspace<'network> {
    pub fn new(network: &'network Network) -> Result<Self, FormError> {
        let parallelism = get_global_parallelism();
        let Laplacian { pattern, analysis, .. } = network.laplacian.as_ref();
        let scratch =
            MemBuffer::try_new(analysis.factorize_numeric_lu_scratch::<f64>(parallelism, Spec::default()).or(analysis.solve_in_place_scratch::<f64>(3, parallelism))).map_err(LuError::from)?;
        Ok(Self { network, values: vec![0.0; pattern.compute_nnz()], numeric: NumericLu::new(), scratch, rhs: vec![[0.0; 3]; analysis.nrows()], positions: network.positions(), parallelism })
    }

    pub fn positions(&mut self, densities: DVectorView<'_, f64>) -> Result<&[Point3<f64>], NEVec<FormError>> {
        let (positions, ..) = self.solve(edge_densities(self.network, densities.as_slice())?)?;
        Ok(positions)
    }

    pub(super) fn solve(&mut self, density: impl Fn(usize) -> f64) -> Result<(&[Point3<f64>], &mut [[f64; 3]], impl FnOnce(&mut [[f64; 3]]) -> Result<(), FormError>), FormError> {
        let Self { network, values, numeric, scratch, rhs, positions, parallelism } = self;
        let Laplacian { pattern, analysis, stencils } = network.laplacian.as_ref();
        iter::zip(rhs.iter_mut(), &network.free).for_each(|(row, &node)| *row = network.nodes[node].load().unwrap_or_default().into());
        values.fill(0.0);
        stencils.iter().enumerate().for_each(|(edge, stencil)| match *stencil {
            Stencil::Interior { diagonal: [first, second], off_diagonal: [forward, backward] } => {
                let weight = density(edge);
                values[first] += weight;
                values[second] += weight;
                values[forward] -= weight;
                values[backward] -= weight;
            }
            Stencil::Boundary { diagonal, row, support } => {
                let weight = density(edge);
                values[diagonal] += weight;
                iter::zip(&mut rhs[row], positions[support].iter()).for_each(|(load, &coordinate)| *load = weight.mul_add(coordinate, *load));
            }
            Stencil::Supported => {}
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
        iter::zip(&network.free, rhs.iter()).for_each(|(&node, &row)| positions[node] = row.into());
        Ok((positions, rhs, backsolve))
    }

    pub(super) fn into_form(self, density: impl Fn(usize) -> f64) -> Form {
        let mut form = Form::new(self.positions, self.network.edges.len());
        self.network.balance(&mut form, |edge, _, span, length| {
            let weight = density(edge);
            (weight * length, weight * span)
        });
        form
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn equilibrium(network: &Network, densities: DVectorView<'_, f64>) -> Result<Form, NEVec<FormError>> {
    let density = edge_densities(network, densities.as_slice())?;
    let mut workspace = Workspace::new(network)?;
    workspace.solve(density).map(drop)?;
    Ok(workspace.into_form(density))
}

fn edge_densities<'values>(network: &Network, densities: &'values [f64]) -> Result<impl Fn(usize) -> f64 + Copy + use<'values>, NEVec<FormError>> {
    network.edge_input(Input::Densities, densities.len(), densities.iter().positions(|density| !density.is_finite()))?;
    Ok(move |edge| densities[edge])
}
