use faer::Mat;
use faer::linalg::solvers::Solve as _;
use faer::sparse::linalg::solvers::Lu;
use faer::sparse::{CreationError, SparseColMat};
use itertools::Itertools as _;
use nalgebra::DVectorView;
use nonempty_collections::NEVec;

use crate::{Form, FormError, Input, Network, balance, form, grounded, spans};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn solved(network: &Network, densities: &[f64]) -> Result<(Lu<usize, f64>, Mat<f64>), FormError> {
    let weights = grounded(&network.index, &network.edges, densities.iter().copied()).map(|(_, value)| value).collect::<Vec<_>>();
    let laplacian = SparseColMat::new_from_argsort(network.symbolic.clone(), &network.argsort, &weights).map_err(CreationError::from)?;
    let factor = Lu::try_new_with_symbolic(network.lu.clone(), laplacian.as_ref())?;
    let (mut free, _) = balance(network, network.anchors.as_ref(), densities);
    factor.solve_in_place(free.as_mut());
    free.as_ref().is_all_finite().ok_or(FormError::Singular)?;
    Ok((factor, free))
}

pub fn equilibrium(network: &Network, densities: DVectorView<'_, f64>) -> Result<Form, NEVec<FormError>> {
    let densities = densities.as_slice();
    network.edge_input(Input::Densities, densities.len(), densities.iter().positions(|density| !density.is_finite()))?;
    let (_, free) = solved(network, densities)?;
    let spans = spans(network, free.as_ref());
    Ok(form(network, free.as_ref(), spans.as_ref(), densities, balance(network, spans.as_ref(), densities)))
}
