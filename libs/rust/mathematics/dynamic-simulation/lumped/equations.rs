use core::cell::{RefCell, RefMut};
use core::{iter, mem};
use std::borrow::Cow;
use std::sync::{Arc, OnceLock};

use diffsol::{
    ConstantOp, ConstantOpSens, ConstantOpSensAdjoint, FaerContext, FaerSparseMat, FaerVec, LinearOp, LinearOpTranspose, Matrix, NonLinearOp, NonLinearOpAdjoint, NonLinearOpJacobian, NonLinearOpSens,
    NonLinearOpSensAdjoint, OdeBuilder, OdeEquations, OdeEquationsRef, OdeSolverProblem, Op, UnitCallable, Vector as _, VectorCommon as _,
};
use faer::Side;
use faer::sparse::linalg::solvers::Llt;
use faer::sparse::{CreationError, Pair, SparseColMatRef, SymbolicSparseColMat};
use itertools::izip;
use petgraph::graph::NodeIndex;
use uom::ConstZero as _;
use uom::si::f64::{HeatCapacity, Power, TemperatureInterval, ThermodynamicTemperature, Time};
use uom::si::power::watt;
use uom::si::temperature_interval;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;

use super::{Network, Node, Options, Scratch, floating};
use crate::DynamicsError;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MATRIX_STRUCTURE]

#[derive(Debug)]
pub(super) struct Structure {
    stiffness: SymbolicSparseColMat<usize>,
    entries: Vec<(usize, usize, f64)>,
    sensitivity: [SymbolicSparseColMat<usize>; 2],
    mass: SymbolicSparseColMat<usize>,
    steady: OnceLock<Llt<usize, f64>>,
}

impl Structure {
    pub(super) fn new(network: &Network) -> Result<Self, CreationError> {
        let states = network.states.len();
        let parameters = network.graph.edge_count() + network.differential.len();
        let stiffness = pattern(states, states, network.stiffness().map(|(row, column, ..)| (row, column)))?;
        let entries = network
            .stiffness()
            .map(|(row, column, edge, sign)| {
                let range = stiffness.col_range(column);
                let slot = range.start + stiffness.row_idx()[range].partition_point(|&index| index < row);
                (slot, edge, sign)
            })
            .collect();
        let responses = network
            .links
            .iter()
            .flat_map(|&(edge, source, target)| [source, target].into_iter().filter_map(move |node| Some((network.rows[node]?, edge))))
            .chain(iter::zip(network.differential.iter().copied(), network.graph.edge_count()..));
        let sensitivity = paired_pattern(states, parameters, responses)?;
        let mass = pattern(states, states, network.differential.iter().map(|&row| (row, row)))?;
        Ok(Self { stiffness, entries, sensitivity, mass, steady: OnceLock::new() })
    }

    pub(super) fn steady(&self, network: &Network, conductance: impl Fn(usize) -> f64) -> Result<&Llt<usize, f64>, DynamicsError> {
        self.steady.get_or_try_init(|| {
            floating(network, |node| matches!(node, Node::Boundary))?;
            let mut values = self.coefficients();
            self.update(&mut values, conductance);
            SparseColMatRef::new(self.stiffness.as_ref(), &values).sp_cholesky(Side::Lower).map_err(DynamicsError::from)
        })
    }

    fn coefficients(&self) -> Vec<f64> { vec![0.0; self.stiffness.row_idx().len()] }

    fn update(&self, values: &mut [f64], conductance: impl Fn(usize) -> f64) {
        values.fill(0.0);
        self.entries.iter().for_each(|&(slot, edge, sign)| values[slot] = conductance(edge).mul_add(sign, values[slot]));
    }

    fn write(&self, values: &[f64], matrix: &mut FaerSparseMat<f64>, scale: impl Fn(usize, usize) -> f64) {
        matrix.inner_mut().iter_mut().for_each(|batch| {
            (0..self.stiffness.ncols()).for_each(|column| {
                let slots = self.stiffness.col_range(column);
                izip!(&mut batch.val_mut()[slots.clone()], &values[slots.clone()], &self.stiffness.row_idx()[slots]).for_each(|(entry, stiffness, &row)| *entry = stiffness * scale(row, column));
            });
        });
    }
}

// --- [MODEL_AND_OUTPUTS]

pub(super) struct Equations<'network> {
    pub(super) network: Cow<'network, Network>,
    sensors: Vec<NodeIndex>,

    temperature: Box<dyn Fn(Time, &mut [ThermodynamicTemperature]) + 'network>,
    heat: Box<dyn Fn(Time, &mut [Power]) + 'network>,

    pub(super) initial: Vec<f64>,
    parameters: Vec<f64>,
    scales: Vec<f64>,
    scratch: RefCell<Scratch>,
    output: [SymbolicSparseColMat<usize>; 2],
    output_sens: [SymbolicSparseColMat<usize>; 2],
    initial_sens: SymbolicSparseColMat<usize>,
    structure: Arc<Structure>,
    stiffness: Vec<f64>,
    context: FaerContext,
}

impl Equations<'_> {
    pub(super) fn temperatures<'sample>(&'sample self, state: &'sample [f64], nodes: impl IntoIterator<Item = usize>) -> impl Iterator<Item = f64> {
        let scratch = self.scratch.borrow();
        nodes.into_iter().map(move |node| self.network.temperature(node, &|row| state[row], &scratch.prescribed))
    }

    pub(super) fn set_inputs(&self, references: &[usize], values: &[f64]) -> bool {
        fn replace<T>(held: &mut T, received: T) -> bool
        where T: PartialEq {
            mem::replace(held, received) != *held
        }
        let mut scratch = self.scratch.borrow_mut();
        iter::zip(references, values).fold(false, |changed, (&reference, &value)| {
            let updated = match self.network.graph[NodeIndex::new(reference)] {
                Node::Boundary => replace(&mut scratch.prescribed[reference], ThermodynamicTemperature::new::<kelvin>(value)),
                Node::Capacity(_) => replace(&mut scratch.heats[reference], Power::new::<watt>(value)),
            };
            changed || updated
        })
    }

    fn drive(&self, scratch: &mut Scratch, time: f64) {
        let instant = Time::new::<second>(time);
        (self.temperature)(instant, &mut scratch.prescribed);
        (self.heat)(instant, &mut scratch.heats);
    }

    fn balanced(&self, x: &FaerVec<f64>, time: f64) -> RefMut<'_, Scratch> {
        let mut scratch = self.scratch.borrow_mut();
        self.drive(&mut scratch, time);
        let state = x.inner().col_as_slice(0);
        scratch.balance(&self.network, |edge| self.parameters[edge], |row| state[row]);
        scratch
    }
}

impl Op for Equations<'_> {
    type T = f64;
    type V = FaerVec<f64>;
    type M = FaerSparseMat<f64>;
    type C = FaerContext;

    fn context(&self) -> &Self::C { &self.context }

    fn nstates(&self) -> usize { self.initial.len() }

    fn nout(&self) -> usize { self.sensors.len() }

    fn nparams(&self) -> usize { self.parameters.len() }
}

impl<'equations> OdeEquationsRef<'equations> for Equations<'_> {
    type Mass = Free<'equations>;
    type Rhs = Free<'equations>;
    type Root = UnitCallable<FaerSparseMat<f64>>;
    type Init = Free<'equations>;
    type Out = &'equations Self;
    type Reset = UnitCallable<FaerSparseMat<f64>>;
}

impl OdeEquations for Equations<'_> {
    fn rhs(&self) -> <Self as OdeEquationsRef<'_>>::Rhs { Free(self) }

    fn mass(&self) -> Option<<Self as OdeEquationsRef<'_>>::Mass> { (self.network.differential.len() < self.nstates()).then_some(Free(self)) }

    fn out(&self) -> Option<<Self as OdeEquationsRef<'_>>::Out> { Some(self) }

    fn init(&self) -> <Self as OdeEquationsRef<'_>>::Init { Free(self) }

    fn set_params(&mut self, p: &Self::V) {
        self.parameters.copy_from_slice(p.inner().col_as_slice(0));
        iter::zip(&self.network.differential, &self.parameters[self.network.graph.edge_count()..]).for_each(|(&row, capacity)| self.scales[row] = capacity.recip());
        self.structure.update(&mut self.stiffness, |edge| self.parameters[edge]);
    }

    fn get_params(&self, p: &mut Self::V) { p.for_each_batch_host([], |held, [], _| held.copy_from_slice(&self.parameters)); }
}

impl NonLinearOp for &Equations<'_> {
    fn call_inplace(&self, x: &Self::V, t: Self::T, y: &mut Self::V) {
        let scratch = &mut *self.scratch.borrow_mut();
        (self.temperature)(Time::new::<second>(t), &mut scratch.prescribed);
        y.for_each_batch_host([x], |outputs, [state], _| {
            iter::zip(outputs, &self.sensors).for_each(|(output, &node)| *output = self.network.temperature(node.index(), &|row| state[row], &scratch.prescribed));
        });
    }
}

impl NonLinearOpJacobian for &Equations<'_> {
    fn jac_mul(&self, x: &Self::V, t: Self::T, v: &Self::V) -> Self::V {
        let mut product = Self::V::zeros(self.nout(), *self.context());
        self.jac_mul_inplace(x, t, v, &mut product);
        product
    }

    fn jac_mul_inplace(&self, _x: &Self::V, _t: Self::T, v: &Self::V, y: &mut Self::V) {
        y.for_each_batch_host([v], |outputs, [direction], _| {
            iter::zip(outputs, &self.sensors).for_each(|(output, &node)| *output = self.network.row(node).map_or_default(|row| direction[row]));
        });
    }

    fn jacobian(&self, x: &Self::V, t: Self::T) -> Self::M {
        let mut jacobian = Self::M::new_from_sparsity(self.nout(), self.nstates(), self.jacobian_sparsity(), *self.context());
        self.jacobian_inplace(x, t, &mut jacobian);
        jacobian
    }

    fn jacobian_inplace(&self, _x: &Self::V, _t: Self::T, y: &mut Self::M) { fill(y, 1.0); }

    fn jacobian_sparsity(&self) -> Option<<Self::M as Matrix>::Sparsity> { Some(self.output[0].clone()) }
}

impl NonLinearOpSens for &Equations<'_> {
    fn sens_mul(&self, _x: &Self::V, _t: Self::T, _v: &Self::V) -> Self::V { Self::V::zeros(self.nout(), *self.context()) }

    fn sens_mul_inplace(&self, _x: &Self::V, _t: Self::T, _v: &Self::V, y: &mut Self::V) { y.fill(0.0); }

    fn sens(&self, _x: &Self::V, _t: Self::T) -> Self::M { Self::M::new_from_sparsity(self.nout(), self.nparams(), self.sens_sparsity(), *self.context()) }

    fn sens_inplace(&self, _x: &Self::V, _t: Self::T, _y: &mut Self::M) {}

    fn sens_sparsity(&self) -> Option<<Self::M as Matrix>::Sparsity> { Some(self.output_sens[0].clone()) }
}

impl NonLinearOpAdjoint for &Equations<'_> {
    fn jac_transpose_mul_inplace(&self, _x: &Self::V, _t: Self::T, directions: &Self::V, y: &mut Self::V) {
        y.for_each_batch_host([directions], |products, [direction], _| {
            products.fill(0.0);
            self.network.readings(&self.sensors).for_each(|(sensor, row)| products[row] -= direction[sensor]);
        });
    }

    fn adjoint_inplace(&self, _x: &Self::V, _t: Self::T, y: &mut Self::M) { fill(y, -1.0); }

    fn adjoint_sparsity(&self) -> Option<<Self::M as Matrix>::Sparsity> { Some(self.output[1].clone()) }
}

impl NonLinearOpSensAdjoint for &Equations<'_> {
    fn sens_transpose_mul_inplace(&self, _x: &Self::V, _t: Self::T, _v: &Self::V, y: &mut Self::V) { y.fill(0.0); }

    fn sens_adjoint_inplace(&self, _x: &Self::V, _t: Self::T, _y: &mut Self::M) {}

    fn sens_adjoint_sparsity(&self) -> Option<<Self::M as Matrix>::Sparsity> { Some(self.output_sens[1].clone()) }
}

// --- [STATE_OPERATORS]

pub(super) struct Free<'equations>(&'equations Equations<'equations>);

impl Free<'_> {
    fn write_sensitivity(&self, x: &FaerVec<f64>, time: f64, y: &mut FaerSparseMat<f64>, entry: impl FnMut((usize, usize, f64)) -> (usize, usize, f64)) {
        let Equations { network, scales, .. } = self.0;
        let scratch = self.0.balanced(x, time);
        let state = x.inner().col_as_slice(0);
        fill(y, 0.0);
        let temperature = |node| network.temperature(node, &|row| state[row], &scratch.prescribed);
        network.sensitivity(scales, &scratch.nets, temperature).map(entry).for_each(|(row, column, value)| y.inner_mut().iter_mut().for_each(|batch| batch[(row, column)] += value));
    }
}

impl Op for Free<'_> {
    type T = f64;
    type V = FaerVec<f64>;
    type M = FaerSparseMat<f64>;
    type C = FaerContext;

    fn context(&self) -> &Self::C { &self.0.context }

    fn nstates(&self) -> usize { self.0.initial.len() }

    fn nout(&self) -> usize { self.0.initial.len() }

    fn nparams(&self) -> usize { self.0.parameters.len() }
}

impl ConstantOp for Free<'_> {
    fn call_inplace(&self, _t: Self::T, y: &mut Self::V) { y.for_each_batch_host([], |state, [], _| state.copy_from_slice(&self.0.initial)); }
}

impl ConstantOpSens for Free<'_> {
    fn sens_mul_inplace(&self, _t: Self::T, _v: &Self::V, y: &mut Self::V) { y.fill(0.0); }

    fn sens_inplace(&self, _t: Self::T, _y: &mut Self::M) {}

    fn sens_sparsity(&self) -> Option<<Self::M as Matrix>::Sparsity> { Some(self.0.initial_sens.clone()) }
}

impl ConstantOpSensAdjoint for Free<'_> {
    fn sens_transpose_mul_inplace(&self, _t: Self::T, _v: &Self::V, y: &mut Self::V) { y.fill(0.0); }
}

impl NonLinearOp for Free<'_> {
    fn call_inplace(&self, x: &Self::V, t: Self::T, y: &mut Self::V) {
        let scratch = &mut *self.0.scratch.borrow_mut();
        self.0.drive(scratch, t);
        y.for_each_batch_host([x], |rates, [state], _| {
            scratch.balance(&self.0.network, |edge| self.0.parameters[edge], |row| state[row]);
            izip!(rates, &scratch.nets, &self.0.scales).for_each(|(rate, net, scale)| *rate = net * scale);
        });
    }
}

impl NonLinearOpJacobian for Free<'_> {
    fn jac_mul_inplace(&self, _x: &Self::V, _t: Self::T, v: &Self::V, y: &mut Self::V) {
        let Equations { network, parameters, scales, .. } = self.0;
        y.for_each_batch_host([v], |products, [direction], _| {
            products.fill(0.0);
            network.conduct(|edge| parameters[edge], |node| network.rows[node].map_or_default(|row| direction[row]), products);
            iter::zip(products, scales).for_each(|(product, scale)| *product *= scale);
        });
    }

    fn jacobian_sparsity(&self) -> Option<<Self::M as Matrix>::Sparsity> { Some(self.0.structure.stiffness.clone()) }

    fn jacobian_inplace(&self, _x: &Self::V, _t: Self::T, y: &mut Self::M) { self.0.structure.write(&self.0.stiffness, y, |row, _| -self.0.scales[row]); }
}

impl NonLinearOpSens for Free<'_> {
    fn sens_mul_inplace(&self, x: &Self::V, time: Self::T, directions: &Self::V, y: &mut Self::V) {
        let scratch = self.0.balanced(x, time);
        let Equations { network, scales, .. } = self.0;
        let state = x.inner().col_as_slice(0);
        y.for_each_batch_host([directions], |products, [direction], _| {
            products.fill(0.0);
            network.conduct(|edge| direction[edge], |node| network.temperature(node, &|row| state[row], &scratch.prescribed), products);
            iter::zip(&network.differential, &direction[network.graph.edge_count()..]).for_each(|(&row, change)| products[row] = (scratch.nets[row] * scales[row]).mul_add(-change, products[row]));
            iter::zip(products, scales).for_each(|(product, scale)| *product *= scale);
        });
    }

    fn sens_inplace(&self, x: &Self::V, t: Self::T, y: &mut Self::M) { self.write_sensitivity(x, t, y, core::convert::identity); }

    fn sens_sparsity(&self) -> Option<<Self::M as Matrix>::Sparsity> { Some(self.0.structure.sensitivity[0].clone()) }
}

impl NonLinearOpAdjoint for Free<'_> {
    fn jac_transpose_mul_inplace(&self, _x: &Self::V, _t: Self::T, directions: &Self::V, y: &mut Self::V) {
        let Equations { network, parameters, scales, .. } = self.0;
        y.for_each_batch_host([directions], |products, [direction], _| {
            products.fill(0.0);
            network.conduct(|edge| -parameters[edge], |node| network.rows[node].map_or_default(|row| direction[row] * scales[row]), products);
        });
    }

    fn adjoint_inplace(&self, _x: &Self::V, _t: Self::T, y: &mut Self::M) { self.0.structure.write(&self.0.stiffness, y, |_, column| self.0.scales[column]); }

    fn adjoint_sparsity(&self) -> Option<<Self::M as Matrix>::Sparsity> { self.jacobian_sparsity() }
}

impl NonLinearOpSensAdjoint for Free<'_> {
    fn sens_transpose_mul_inplace(&self, x: &Self::V, time: Self::T, directions: &Self::V, y: &mut Self::V) {
        let scratch = self.0.balanced(x, time);
        let Equations { network, scales, .. } = self.0;
        let state = x.inner().col_as_slice(0);
        let temperature = |node| network.temperature(node, &|row| state[row], &scratch.prescribed);
        y.for_each_batch_host([directions], |products, [direction], _| {
            let weight = |node: usize| network.rows[node].map_or_default(|row| direction[row] * scales[row]);
            let (conductances, capacities) = products.split_at_mut(network.graph.edge_count());
            conductances.fill(0.0);
            network.links.iter().for_each(|&(edge, source, target)| conductances[edge] = (temperature(source) - temperature(target)) * (weight(source) - weight(target)));
            iter::zip(capacities, &network.differential).for_each(|(product, &row)| *product = direction[row] * scales[row] * scratch.nets[row] * scales[row]);
        });
    }

    fn sens_adjoint_inplace(&self, x: &Self::V, t: Self::T, y: &mut Self::M) { self.write_sensitivity(x, t, y, |(row, column, value)| (column, row, -value)); }

    fn sens_adjoint_sparsity(&self) -> Option<<Self::M as Matrix>::Sparsity> { Some(self.0.structure.sensitivity[1].clone()) }
}

impl LinearOp for Free<'_> {
    fn gemv_inplace(&self, x: &Self::V, _t: Self::T, beta: Self::T, y: &mut Self::V) {
        y.for_each_batch_host([x], |products, [direction], _| {
            products.iter_mut().for_each(|product| *product *= beta);
            self.0.network.differential.iter().for_each(|&row| products[row] += direction[row]);
        });
    }

    fn matrix_inplace(&self, _t: Self::T, y: &mut Self::M) { fill(y, 1.0); }

    fn sparsity(&self) -> Option<<Self::M as Matrix>::Sparsity> { Some(self.0.structure.mass.clone()) }
}

impl LinearOpTranspose for Free<'_> {
    fn gemv_transpose_inplace(&self, x: &Self::V, time: Self::T, beta: Self::T, y: &mut Self::V) { LinearOp::gemv_inplace(self, x, time, beta, y); }

    fn transpose_inplace(&self, t: Self::T, y: &mut Self::M) { self.matrix_inplace(t, y); }

    fn transpose_sparsity(&self) -> Option<<Self::M as Matrix>::Sparsity> { self.sparsity() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn transient<'network>(
    network: Cow<'network, Network>,
    initial: Cow<'_, [ThermodynamicTemperature]>,
    start: Time,
    temperature: Box<dyn Fn(Time, &mut [ThermodynamicTemperature]) + 'network>,
    heat: Box<dyn Fn(Time, &mut [Power]) + 'network>,
    options: Options<Vec<NodeIndex>>,
) -> Result<OdeSolverProblem<Equations<'network>>, DynamicsError> {
    let Options { rtol, atol, sens_rtol, sens_atol, sensors } = options;
    floating(&network, |node| match node {
        Node::Capacity(capacity) => *capacity > HeatCapacity::ZERO,
        Node::Boundary => true,
    })?;
    let state = network.free(initial.as_ref()).map(ThermodynamicTemperature::get::<kelvin>).collect::<Vec<_>>();
    (!state.is_empty()).ok_or(DynamicsError::State { nodes: network.graph.node_count() })?;
    let parameters = network.parameters().map(|(_, value)| value).collect::<Vec<_>>();
    let (scales, scratch) = (vec![1.0; state.len()], Scratch::new(&network, initial.into_owned()));

    let structure = network.structure()?.clone();
    let stiffness = structure.coefficients();
    let (states, outputs, inputs) = (state.len(), sensors.len(), parameters.len());
    let output = paired_pattern(outputs, states, network.readings(&sensors))?;
    let output_sens = paired_pattern(outputs, inputs, [])?;
    let initial_sens = pattern(states, inputs, [])?;

    let interval = |tolerance: TemperatureInterval| [tolerance.get::<temperature_interval::kelvin>()];
    let builder = atol.map(interval).into_iter().fold(rtol.into_iter().fold(OdeBuilder::<FaerSparseMat<f64>>::new(), OdeBuilder::rtol), OdeBuilder::atol);
    let sensitive = sens_atol.map(interval).into_iter().fold(sens_rtol.into_iter().fold(builder, OdeBuilder::sens_rtol), OdeBuilder::sens_atol);
    sens_atol
        .or(atol)
        .map(|tolerance| parameters.iter().map(|value| tolerance.get::<temperature_interval::kelvin>() / value.abs()).collect::<Vec<_>>())
        .into_iter()
        .fold(sens_rtol.or(rtol).into_iter().fold(sensitive, OdeBuilder::param_rtol), OdeBuilder::param_atol)
        .t0(start.get::<second>())
        .p(parameters.iter().copied())
        .param_scales(parameters.iter().copied())
        .build_from_eqn(Equations {
            network,
            sensors,
            temperature,
            heat,
            initial: state,
            parameters,
            scales,
            scratch: RefCell::new(scratch),
            output,
            output_sens,
            initial_sens,
            structure,
            stiffness,
            context: FaerContext::default(),
        })
        .map(|mut problem| {
            problem.atol.for_each_batch_host([], |tolerances, [], _| {
                problem
                    .eqn
                    .network
                    .free(problem.eqn.network.graph.raw_nodes())
                    .enumerate()
                    .filter(|(_, node)| matches!(node.weight, Node::Capacity(capacity) if capacity <= HeatCapacity::ZERO))
                    .for_each(|(row, _)| tolerances[row] = f64::INFINITY);
            });
            problem
        })
        .map_err(DynamicsError::from)
}

fn fill(matrix: &mut FaerSparseMat<f64>, value: f64) { matrix.inner_mut().iter_mut().for_each(|batch| batch.val_mut().fill(value)); }

fn paired_pattern(nrows: usize, ncols: usize, entries: impl IntoIterator<Item = (usize, usize)>) -> Result<[SymbolicSparseColMat<usize>; 2], CreationError> {
    let forward = pattern(nrows, ncols, entries)?;
    let transpose = forward.transpose().to_col_major()?;
    Ok([forward, transpose])
}

fn pattern(nrows: usize, ncols: usize, entries: impl IntoIterator<Item = (usize, usize)>) -> Result<SymbolicSparseColMat<usize>, CreationError> {
    SymbolicSparseColMat::try_new_from_indices(nrows, ncols, &entries.into_iter().map(|(row, column)| Pair::new(row, column)).collect::<Vec<_>>()).map(|(symbolic, _)| symbolic)
}
