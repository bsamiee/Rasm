use core::iter;
use std::borrow::Cow;
use std::collections::HashSet;
use std::sync::{Arc, OnceLock};

use diffsol::{
    DefaultSolver, FaerContext, FaerSparseMat, FaerVec, NewtonNonlinearSolver, NoLineSearch, NonLinearOp as _, OdeEquations as _, OdeEquationsAdjoint, OdeEquationsImplicitAdjoint,
    OdeEquationsImplicitSens, OdeSolverMethod, OdeSolverProblem, OdeSolverState as _, OdeSolverStopReason, VectorCommon as _,
};
use equations::{Equations, transient};
use faer::linalg::solvers::Solve as _;
use faer::sparse::linalg::solvers::Llt;
use faer::sparse::{SparseColMat, Triplet};
use faer::{ColMut, Side};
use itertools::{Either, Itertools as _, izip};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use petgraph::algo::kosaraju_scc;
use petgraph::graph::{EdgeIndex, NodeIndex, UnGraph};
use petgraph::visit::{EdgeRef as _, IntoNodeReferences as _};
use uom::ConstZero as _;
use uom::fmt::DisplayStyle::Abbreviation;
use uom::si::f64::{HeatCapacity, Power, TemperatureInterval, ThermalConductance, ThermodynamicTemperature, Time};
use uom::si::heat_capacity::joule_per_kelvin;
use uom::si::power::{self, watt};
use uom::si::temperature_interval;
use uom::si::thermal_conductance::watt_per_kelvin;
use uom::si::thermodynamic_temperature::{self, kelvin};
use uom::si::time::second;
use validated::Validated;

use crate::DynamicsError;
use crate::ode::Method;
use crate::ports::{BaseUnit, Causality, Kind, Port};

mod equations;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Quantity {
    State,
    Sensitivity,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Node {
    Capacity(HeatCapacity),
    Boundary,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Parameter {
    Conductance(EdgeIndex),
    Capacity(NodeIndex),
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Options<Sensors = Option<NEVec<NodeIndex>>> {
    pub rtol: Option<f64>,
    pub atol: Option<TemperatureInterval>,
    pub sens_rtol: Option<f64>,
    pub sens_atol: Option<TemperatureInterval>,
    pub sensors: Sensors,
}

#[derive(Debug, Clone)]
pub struct Network {
    pub mut(self) graph: UnGraph<Node, ThermalConductance>,
    rows: Vec<Option<usize>>,
    states: Vec<usize>,
    differential: Vec<usize>,
    links: Vec<(usize, usize, usize)>,
    steady: Arc<OnceLock<Llt<usize, f64>>>,
}

impl Network {
    pub fn new(graph: UnGraph<Node, ThermalConductance>) -> Result<Self, NEVec<DynamicsError>> {
        graph
            .node_references()
            .filter_map(|(node, &weight)| match weight {
                Node::Capacity(capacity) => (!capacity.is_finite() || capacity < HeatCapacity::ZERO).then_some(DynamicsError::Capacity { node, capacity }),
                Node::Boundary => None,
            })
            .chain(graph.edge_references().filter_map(|edge| {
                let conductance = *edge.weight();
                (!(conductance.is_normal() && conductance.is_sign_positive())).then_some(DynamicsError::Conductance { edge: edge.id(), conductance })
            }))
            .map(Err)
            .collect::<Validated<(), _>>()
            .ok()?;
        let states = graph.node_weights().positions(|node| matches!(node, Node::Capacity(_))).collect::<Vec<_>>();
        let mut rows = vec![None; graph.node_count()];
        states.iter().enumerate().for_each(|(row, &node)| rows[node] = Some(row));
        let differential = states.iter().positions(|&node| matches!(graph[NodeIndex::new(node)], Node::Capacity(capacity) if capacity > HeatCapacity::ZERO)).collect();
        let links = graph
            .edge_references()
            .filter_map(|edge| {
                let (source, target) = (edge.source().index(), edge.target().index());
                (source != target && (rows[source].is_some() || rows[target].is_some())).then_some((edge.id().index(), source, target))
            })
            .collect();
        Ok(Self { graph, rows, states, differential, links, steady: Arc::default() })
    }

    fn row(&self, node: NodeIndex) -> Option<usize> { self.rows[node.index()] }

    fn free<'values, Value>(&self, values: &'values [Value]) -> impl ExactSizeIterator<Item = &'values Value> { self.states.iter().map(|&node| &values[node]) }

    fn links(&self) -> impl Iterator<Item = (usize, usize, usize)> { self.links.iter().copied() }

    fn temperature(&self, node: usize, state: &impl Fn(usize) -> f64, prescribed: &[ThermodynamicTemperature]) -> f64 { self.rows[node].map_or_else(|| prescribed[node].get::<kelvin>(), state) }

    fn conduct(&self, conductance: impl Fn(usize) -> f64, temperature: impl Fn(usize) -> f64, inflows: &mut [f64]) {
        self.links().for_each(|(edge, source, target)| {
            let flow = conductance(edge) * (temperature(source) - temperature(target));
            self.rows[source].into_iter().for_each(|row| inflows[row] -= flow);
            self.rows[target].into_iter().for_each(|row| inflows[row] += flow);
        });
    }

    fn stiffness(&self) -> impl Iterator<Item = (usize, usize, usize, f64)> {
        self.links().flat_map(|(edge, source, target)| {
            let (source, target) = (self.rows[source], self.rows[target]);
            [(source, source, 1.0), (target, target, 1.0), (source, target, -1.0), (target, source, -1.0)].into_iter().filter_map(move |(row, column, sign)| Some((row?, column?, edge, sign)))
        })
    }

    fn sensitivity(&self, scales: &[f64], nets: &[f64], temperature: impl Fn(usize) -> f64) -> impl Iterator<Item = (usize, usize, f64)> {
        self.links()
            .flat_map(move |(edge, source, target)| {
                let change = temperature(source) - temperature(target);
                [(source, -change), (target, change)].into_iter().filter_map(move |(node, value)| {
                    let row = self.rows[node]?;
                    Some((row, edge, value * scales[row]))
                })
            })
            .chain(iter::zip(&self.differential, self.graph.edge_count()..).map(|(&row, column)| (row, column, -nets[row] * scales[row] * scales[row])))
    }

    fn masses(&self) -> impl Iterator<Item = (usize, usize, f64)> { self.differential.iter().map(|&row| (row, row, 1.0)) }

    fn readings(&self, sensors: &[NodeIndex]) -> impl Iterator<Item = (usize, usize)> { sensors.iter().enumerate().filter_map(|(sensor, &node)| Some((sensor, self.row(node)?))) }

    pub fn parameters(&self) -> impl Iterator<Item = (Parameter, f64)> {
        self.graph.edge_references().map(|edge| (Parameter::Conductance(edge.id()), edge.weight().get::<watt_per_kelvin>())).chain(self.differential.iter().filter_map(|&row| {
            let node = NodeIndex::new(self.states[row]);
            match self.graph[node] {
                Node::Capacity(capacity) => Some((Parameter::Capacity(node), capacity.get::<joule_per_kelvin>())),
                Node::Boundary => None,
            }
        }))
    }

    pub fn steady(&self, time: Time, temperature: impl Fn(Time, &mut [ThermodynamicTemperature]), heat: impl Fn(Time, &mut [Power])) -> Result<Vec<ThermodynamicTemperature>, DynamicsError> {
        let conductance = |edge: usize| self.graph.raw_edges()[edge].weight.get::<watt_per_kelvin>();
        let factor = self.steady.get_or_try_init(|| {
            floating(self, |node| matches!(node, Node::Boundary))?;
            let states = self.states.len();
            let entries = self.stiffness().filter(|&(row, column, ..)| row >= column).map(|(row, column, edge, sign)| Triplet::new(row, column, sign * conductance(edge))).collect::<Vec<_>>();
            Ok::<_, DynamicsError>(SparseColMat::try_new_from_triplets(states, states, &entries)?.sp_cholesky(Side::Lower)?)
        })?;
        let mut scratch = Scratch::new(self, vec![ThermodynamicTemperature::default(); self.graph.node_count()]);
        temperature(time, &mut scratch.prescribed);
        heat(time, &mut scratch.heats);
        izip!(self.graph.node_indices(), self.graph.node_weights(), &scratch.prescribed, &scratch.heats)
            .filter_map(|(node, weight, &prescribed, &gain)| match weight {
                Node::Boundary => (!prescribed.is_finite()).then_some((node, Either::Left(prescribed))),
                Node::Capacity(_) => (!gain.is_finite()).then_some((node, Either::Right(gain))),
            })
            .try_into_nonempty_iter()
            .map(NonEmptyIterator::collect::<NEVec<_>>)
            .map_or(Ok(()), |values| Err(DynamicsError::Forcing { time, values }))?;
        scratch.balance(self, conductance, |_| 0.0);
        factor.solve_in_place(ColMut::from_slice_mut(&mut scratch.nets));
        Ok(Vec::from_fn(self.rows.len(), |node| ThermodynamicTemperature::new::<kelvin>(self.temperature(node, &|row| scratch.nets[row], &scratch.prescribed))))
    }

    pub fn problem<'network, Temperature, Heat>(
        network: Cow<'network, Self>,
        initial: Cow<'_, [ThermodynamicTemperature]>,
        start: Time,
        temperature: Temperature,
        heat: Heat,
        options: Options,
    ) -> Result<
        OdeSolverProblem<
            impl OdeEquationsImplicitSens<M = FaerSparseMat<f64>, V = FaerVec<f64>, T = f64, C = FaerContext> + OdeEquationsImplicitAdjoint + OdeEquationsAdjoint + use<'network, Temperature, Heat>,
        >,
        DynamicsError,
    >
    where
        Temperature: Fn(Time, &mut [ThermodynamicTemperature]) + 'network,
        Heat: Fn(Time, &mut [Power]) + 'network,
    {
        let options = settings(&network, &initial, options)?;
        transient(network, initial, start, Box::new(temperature), Box::new(heat), options)
    }
}

struct Scratch {
    prescribed: Vec<ThermodynamicTemperature>,
    heats: Vec<Power>,
    nets: Vec<f64>,
}

impl Scratch {
    fn new(network: &Network, prescribed: Vec<ThermodynamicTemperature>) -> Self { Self { prescribed, heats: vec![Power::ZERO; network.rows.len()], nets: vec![0.0; network.states.len()] } }

    fn balance(&mut self, network: &Network, conductance: impl Fn(usize) -> f64, state: impl Fn(usize) -> f64) {
        self.nets.fill(0.0);
        network.conduct(conductance, |node| network.temperature(node, &state, &self.prescribed), &mut self.nets);
        iter::zip(&mut self.nets, network.free(&self.heats)).for_each(|(net, heat)| *net += heat.get::<watt>());
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, thiserror::Error)]
pub enum Setting {
    #[error("initial temperature of node {} is not finite", node.index())]
    InitialTemperature { node: NodeIndex },
    #[error("{quantity} relative tolerance {value} is negative or not finite")]
    RelativeTolerance { quantity: Quantity, value: f64 },
    #[error("{quantity} absolute tolerance {} is not a positive normal number", value.into_format_args(temperature_interval::kelvin, Abbreviation))]
    AbsoluteTolerance { quantity: Quantity, value: TemperatureInterval },
    #[error("sensor node {} lies outside a network of {nodes} nodes", sensor.index())]
    Sensor { sensor: NodeIndex, nodes: usize },
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(derive_more::Debug, derive_more::AsRef)]
pub struct Instance {
    #[debug(skip)]
    problem: OdeSolverProblem<Equations<'static>>,
    method: Method,
    #[as_ref([Port])]
    ports: Vec<Port>,
}

impl Instance {
    pub(crate) fn set(&self, references: &[usize], values: &[f64]) { self.problem.eqn.set_inputs(references, values); }

    pub(crate) fn initialize(&mut self, time: Time, (incoming, inputs): (&[usize], &[f64]), (outgoing, outputs): (&[usize], &mut [f64])) -> Result<(), DynamicsError> {
        self.set(incoming, inputs);
        self.problem.t0 = time.get::<second>();
        let solved = self.problem.eqn.mass().map(|_| self.problem.bdf_state::<<FaerSparseMat<f64> as DefaultSolver>::LS>()).transpose()?;
        solved.into_iter().for_each(|state| self.problem.eqn.initial.copy_from_slice(state.as_ref().y.inner().col_as_slice(0)));
        let equations = &self.problem.eqn;
        iter::zip(outputs, equations.temperatures(&equations.initial, outgoing.iter().copied())).for_each(|(slot, value)| *slot = value);
        Ok(())
    }

    pub(crate) fn stepper(&self) -> impl FnMut(&[usize], &[f64], Time, &[usize], &mut [f64]) -> Result<(), DynamicsError> {
        fn advancing<'problem>(mut solver: impl OdeSolverMethod<'problem, Equations<'static>>) -> impl FnMut(bool, Time, &[usize], &mut [f64]) -> Result<(), DynamicsError> {
            let problem = solver.problem();
            let mut initializer = problem.eqn.mass().map(|_| NewtonNonlinearSolver::new(<<FaerSparseMat<f64> as DefaultSolver>::LS>::default(), NoLineSearch));
            let order = solver.order();
            move |changed, next, outgoing, outputs| {
                changed
                    .then(|| {
                        let mut state = solver.state_mut();
                        match &mut initializer {
                            Some(initializer) => state.set_consistent(problem, initializer)?,
                            None => problem.eqn.rhs().call_inplace(state.y, *state.t, state.dy),
                        }
                        state.set_step_size(problem.h0, &problem.atol, problem.rtol, &problem.eqn, order);
                        Ok::<_, DynamicsError>(())
                    })
                    .transpose()?;
                solver.set_stop_time(next.get::<second>())?;
                iter::from_fn(|| solver.step().map(|reason| matches!(reason, OdeSolverStopReason::InternalTimestep).then_some(())).transpose()).collect::<Result<(), _>>()?;
                let values = solver.state().y.inner().col_as_slice(0);
                problem.eqn.temperatures(values, 0..problem.eqn.network.graph.node_count()).all(f64::is_finite).ok_or(DynamicsError::Diverged { time: Some(next) })?;
                iter::zip(outputs, problem.eqn.temperatures(values, outgoing.iter().copied())).for_each(|(held, value)| *held = value);
                Ok(())
            }
        }
        let (problem, method) = (&self.problem, self.method);
        let mut initialized = None;
        move |incoming, inputs, next, outgoing, outputs| {
            let changed = problem.eqn.set_inputs(incoming, inputs);
            let restart = changed && initialized.is_some();
            initialized.get_or_try_insert_with(|| {
                let advance: Box<dyn FnMut(bool, Time, &[usize], &mut [f64]) -> Result<(), DynamicsError>> = match method {
                    Method::Bdf => Box::new(advancing(problem.bdf::<<FaerSparseMat<f64> as DefaultSolver>::LS>()?)),
                    Method::TrBdf2 => Box::new(advancing(problem.tr_bdf2::<<FaerSparseMat<f64> as DefaultSolver>::LS>()?)),
                    Method::Esdirk34 => Box::new(advancing(problem.esdirk34::<<FaerSparseMat<f64> as DefaultSolver>::LS>()?)),
                    Method::Tsit45 => Box::new(advancing(problem.tsit45()?)),
                };
                Ok::<_, DynamicsError>(advance)
            })?(restart, next, outgoing, outputs)
        }
    }

    pub fn new(network: Network, initial: Vec<ThermodynamicTemperature>, method: Method, options: Options) -> Result<Self, DynamicsError> {
        let options = settings(&network, &initial, options)?;
        let outputs = options.sensors.iter().copied().collect::<HashSet<_>>();
        let temperature = |reference, causality| Port {
            name: format!("temperature of node {reference}"),
            causality,
            reference,
            kind: Kind::Real(Some(BaseUnit::of::<thermodynamic_temperature::Dimension>())),
            start: initial.get(reference).map(ThermodynamicTemperature::get::<kelvin>),
        };
        let ports = network
            .graph
            .node_weights()
            .enumerate()
            .map(|(reference, node)| match node {
                Node::Boundary => temperature(reference, Causality::Input),
                Node::Capacity(_) => Port {
                    name: format!("heat into node {reference}"),
                    causality: Causality::Input,
                    reference,
                    kind: Kind::Real(Some(BaseUnit::of::<power::Dimension>())),
                    start: Some(Power::ZERO.get::<watt>()),
                },
            })
            .chain(network.graph.node_indices().filter(|node| outputs.contains(node)).map(|node| temperature(node.index(), Causality::Output)))
            .collect();
        let problem = transient(Cow::Owned(network), Cow::Owned(initial), Time::ZERO, Box::new(|_, _| ()), Box::new(|_, _| ()), Options { sensors: Vec::new(), ..options })?;
        Ok(Self { problem, method, ports })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn settings(network: &Network, initial: &[ThermodynamicTemperature], options: Options) -> Result<Options<Vec<NodeIndex>>, DynamicsError> {
    let Options { rtol, atol, sens_rtol, sens_atol, .. } = options;
    let (nodes, found) = (network.graph.node_count(), initial.len());
    (found == nodes).ok_or(DynamicsError::Initial { nodes, found })?;
    let selected = match options.sensors {
        None => Validated::Good(network.graph.node_indices().collect()),
        Some(sensors) => sensors.iter().copied().filter(|sensor| sensor.index() >= nodes).map(|sensor| Err(Setting::Sensor { sensor, nodes })).collect::<Validated<(), _>>().map(|()| sensors.into()),
    };
    iter::chain(
        initial.iter().positions(|start_temperature| !start_temperature.is_finite()).map(|node| Setting::InitialTemperature { node: NodeIndex::new(node) }),
        [(Quantity::State, rtol), (Quantity::Sensitivity, sens_rtol)]
            .into_iter()
            .filter_map(|(quantity, tolerance)| tolerance.filter(|&value| !(value.is_finite() && value >= 0.0)).map(|value| Setting::RelativeTolerance { quantity, value })),
    )
    .chain(
        [(Quantity::State, atol), (Quantity::Sensitivity, sens_atol)]
            .into_iter()
            .filter_map(|(quantity, tolerance)| tolerance.filter(|value| !(value.is_normal() && value.is_sign_positive())).map(|value| Setting::AbsoluteTolerance { quantity, value })),
    )
    .map(Err)
    .collect::<Validated<(), _>>()
    .map2(selected, |(), sensors| Options { rtol, atol, sens_rtol, sens_atol, sensors })
    .ok()
    .map_err(|settings| DynamicsError::Settings { settings })
}

fn floating(network: &Network, anchored: impl Fn(&Node) -> bool) -> Result<(), DynamicsError> {
    kosaraju_scc(&network.graph)
        .into_iter()
        .filter(|component| !component.iter().any(|&node| anchored(&network.graph[node])))
        .try_into_nonempty_iter()
        .map(NonEmptyIterator::collect::<NEVec<_>>)
        .map_or(Ok(()), |components| Err(DynamicsError::Floating { components }))
}
