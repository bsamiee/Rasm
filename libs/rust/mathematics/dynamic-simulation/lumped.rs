use core::iter;
use std::borrow::Cow;
use std::collections::HashSet;

use diffsol::{
    DefaultSolver, FaerContext, FaerSparseMat, FaerVec, OdeEquationsAdjoint, OdeEquationsImplicitAdjoint, OdeEquationsImplicitSens, OdeSolverMethod, OdeSolverProblem, OdeSolverState as _,
    OdeSolverStopReason, VectorCommon as _,
};
use equations::{Equations, transient};
use faer::linalg::solvers::Solve as _;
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

use crate::ode::Method;
use crate::{BaseUnit, Causality, DynamicsError, Kind, Port};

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
        let mut states = 0_usize..;
        let rows = graph.node_weights().map(|node| matches!(node, Node::Capacity(_)).then(|| states.next()).flatten()).collect();
        Ok(Self { graph, rows })
    }

    fn row(&self, node: NodeIndex) -> Option<usize> { self.rows[node.index()] }

    fn free<'values, Value>(&self, values: &'values [Value]) -> impl Iterator<Item = &'values Value> { iter::zip(&self.rows, values).filter(|(row, _)| row.is_some()).map(|(_, value)| value) }

    fn capacities(&self) -> impl Iterator<Item = HeatCapacity> {
        self.graph.node_weights().filter_map(|node| match node {
            Node::Capacity(capacity) => Some(*capacity),
            Node::Boundary => None,
        })
    }

    fn holding<Slot>(&self, slots: impl IntoIterator<Item = Slot>) -> impl Iterator<Item = Option<Slot>> {
        let mut slots = slots.into_iter();
        self.capacities().map(move |capacity| (capacity > HeatCapacity::ZERO).then(|| slots.next()).flatten())
    }

    fn links(&self) -> impl Iterator<Item = (usize, usize, usize)> {
        self.graph.raw_edges().iter().enumerate().filter_map(|(index, edge)| {
            let (source, target) = (edge.source().index(), edge.target().index());
            (source != target && (self.rows[source].is_some() || self.rows[target].is_some())).then_some((index, source, target))
        })
    }

    fn temperature(&self, node: usize, state: &impl Fn(usize) -> f64, prescribed: &[ThermodynamicTemperature]) -> f64 { self.rows[node].map_or_else(|| prescribed[node].get::<kelvin>(), state) }

    fn conduct(&self, conductance: impl Fn(usize) -> f64, temperature: impl Fn(usize) -> f64, inflows: &mut [f64]) {
        inflows.fill(0.0);
        self.links().for_each(|(edge, source, target)| {
            let flow = conductance(edge) * (temperature(source) - temperature(target));
            self.rows[source].into_iter().for_each(|row| inflows[row] -= flow);
            self.rows[target].into_iter().for_each(|row| inflows[row] += flow);
        });
    }

    fn stiffness(&self, conductance: impl Fn(usize) -> f64) -> impl Iterator<Item = (usize, usize, f64)> {
        self.links()
            .flat_map(move |(edge, source, target)| {
                let (source, target, conductance) = (self.rows[source], self.rows[target], conductance(edge));
                [(source, source, conductance), (target, target, conductance), (source, target, -conductance), (target, source, -conductance)]
            })
            .filter_map(|(row, column, value)| Some((row?, column?, value)))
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
            .chain(izip!(0_usize.., self.holding(self.graph.edge_count()..), nets, scales).filter_map(|(row, column, net, scale)| Some((row, column?, -net * scale * scale))))
    }

    fn masses(&self) -> impl Iterator<Item = (usize, usize, f64)> { self.capacities().positions(|capacity| capacity > HeatCapacity::ZERO).map(|row| (row, row, 1.0)) }

    fn readings(&self, sensors: &[NodeIndex]) -> impl Iterator<Item = (usize, usize)> { sensors.iter().enumerate().filter_map(|(sensor, &node)| Some((sensor, self.row(node)?))) }

    pub fn parameters(&self) -> impl Iterator<Item = (Parameter, f64)> {
        self.graph.edge_references().map(|edge| (Parameter::Conductance(edge.id()), edge.weight().get::<watt_per_kelvin>())).chain(self.graph.node_references().filter_map(|(node, &weight)| {
            match weight {
                Node::Capacity(capacity) => (capacity > HeatCapacity::ZERO).then(|| (Parameter::Capacity(node), capacity.get::<joule_per_kelvin>())),
                Node::Boundary => None,
            }
        }))
    }

    pub fn steady(&self, time: Time, temperature: impl Fn(Time, &mut [ThermodynamicTemperature]), heat: impl Fn(Time, &mut [Power])) -> Result<Vec<ThermodynamicTemperature>, DynamicsError> {
        floating(self, |node| matches!(node, Node::Boundary))?;
        let conductance = |edge: usize| self.graph.raw_edges()[edge].weight.get::<watt_per_kelvin>();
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
        let states = scratch.nets.len();
        scratch.balance(self, conductance, |_| 0.0);
        SparseColMat::<usize, f64>::try_new_from_triplets(states, states, &self.stiffness(conductance).map(|(row, column, value)| Triplet::new(row, column, value)).collect::<Vec<_>>())?
            .sp_cholesky(Side::Lower)?
            .solve_in_place(ColMut::from_slice_mut(&mut scratch.nets));
        Ok(Vec::from_fn(self.rows.len(), |node| ThermodynamicTemperature::new::<kelvin>(self.temperature(node, &|row| scratch.nets[row], &scratch.prescribed))))
    }

    pub fn problem<'network, Temperature, Heat>(
        &'network self,
        initial: &[ThermodynamicTemperature],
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
        let options = settings(self, initial, options)?;
        transient(Cow::Borrowed(self), initial, start, Box::new(temperature), Box::new(heat), options)
    }
}

struct Scratch {
    prescribed: Vec<ThermodynamicTemperature>,
    heats: Vec<Power>,
    nets: Vec<f64>,
}

impl Scratch {
    fn new(network: &Network, prescribed: Vec<ThermodynamicTemperature>) -> Self {
        Self { prescribed, heats: vec![Power::ZERO; network.rows.len()], nets: vec![0.0; network.rows.iter().flatten().count()] }
    }

    fn balance(&mut self, network: &Network, conductance: impl Fn(usize) -> f64, state: impl Fn(usize) -> f64) {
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
    state: Vec<f64>,
    #[as_ref([Port])]
    ports: Vec<Port>,
}

impl Instance {
    pub(crate) fn set(&mut self, references: &[usize], values: &[f64]) -> Result<(), DynamicsError> {
        let equations = &mut self.problem.eqn;
        let scratch = equations.scratch.get_mut();
        iter::zip(references, values).try_for_each(|(&reference, &value)| {
            match equations.network.graph.node_weight(NodeIndex::new(reference)) {
                Some(Node::Boundary) => scratch.prescribed.get_mut(reference).map(|held| *held = ThermodynamicTemperature::new::<kelvin>(value)),
                Some(Node::Capacity(_)) => scratch.heats.get_mut(reference).map(|held| *held = Power::new::<watt>(value)),
                None => None,
            }
            .ok_or(DynamicsError::Reference { reference })
        })
    }

    pub(crate) fn initialize(&mut self, time: Time) -> Result<(), DynamicsError> {
        self.problem.t0 = time.get::<second>();
        let state = self.problem.bdf_state::<<FaerSparseMat<f64> as DefaultSolver>::LS>()?;
        let equations = &self.problem.eqn;
        let scratch = equations.scratch.borrow();
        let solved = state.as_ref().y.inner().col_as_slice(0);
        self.state.iter_mut().enumerate().for_each(|(node, held)| *held = equations.network.temperature(node, &|row| solved[row], &scratch.prescribed));
        Ok(())
    }

    pub(crate) fn get(&self, references: &[usize], values: &mut [f64]) -> Result<(), DynamicsError> {
        iter::zip(references, values).try_for_each(|(&reference, slot)| self.state.get(reference).map(|&held| *slot = held).ok_or(DynamicsError::Reference { reference }))
    }

    pub(crate) fn step(&mut self, time: Time, next: Time) -> Result<(), DynamicsError> {
        fn advance<'problem>(mut solver: impl OdeSolverMethod<'problem, Equations<'static>>, next: Time, temperatures: &mut [f64]) -> Result<(), DynamicsError> {
            solver.set_stop_time(next.get::<second>())?;
            iter::from_fn(|| solver.step().map(|reason| matches!(reason, OdeSolverStopReason::InternalTimestep).then_some(())).transpose()).collect::<Result<(), _>>()?;
            let terminal = solver.state();
            let values = terminal.y.inner().col_as_slice(0);
            let equations = &solver.problem().eqn;
            let scratch = equations.scratch.borrow();
            let temperature = |node| equations.network.temperature(node, &|row| values[row], &scratch.prescribed);
            (0..temperatures.len()).all(|node| temperature(node).is_finite()).ok_or(DynamicsError::Diverged { time: Some(next) })?;
            temperatures.iter_mut().enumerate().for_each(|(node, held)| *held = temperature(node));
            Ok(())
        }

        let Self { problem, state, method, .. } = self;
        problem.t0 = time.get::<second>();
        iter::zip(&mut problem.eqn.initial, problem.eqn.network.free(state)).for_each(|(held, &temperature)| *held = temperature);
        match method {
            Method::Bdf => advance(problem.bdf::<<FaerSparseMat<f64> as DefaultSolver>::LS>()?, next, state),
            Method::TrBdf2 => advance(problem.tr_bdf2::<<FaerSparseMat<f64> as DefaultSolver>::LS>()?, next, state),
            Method::Esdirk34 => advance(problem.esdirk34::<<FaerSparseMat<f64> as DefaultSolver>::LS>()?, next, state),
            Method::Tsit45 => advance(problem.tsit45()?, next, state),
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
        let problem = transient(Cow::Owned(network), &initial, Time::ZERO, Box::new(|_, _| ()), Box::new(|_, _| ()), Options { sensors: Vec::new(), ..options })?;
        Ok(Self { problem, method, state: initial.into_iter().map(|held| held.get::<kelvin>()).collect(), ports })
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
