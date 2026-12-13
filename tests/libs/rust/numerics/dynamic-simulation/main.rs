#![feature(deref_patterns, iterator_try_collect)]

use nonempty_collections::NEVec;
use petgraph::data::{Element, FromElements as _};
use petgraph::graph::UnGraph;
use rasm_dynamic_simulation::{DynamicsError, Grid, Network, Node, Options};
use uom::si::f64::{HeatCapacity, TemperatureInterval, ThermalConductance, ThermodynamicTemperature, Time};
use uom::si::heat_capacity::joule_per_kelvin;
use uom::si::temperature_interval;
use uom::si::thermal_conductance::watt_per_kelvin;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    InvalidSettingsError,
    FloatingComponentError,
    ValidScenarioBetweenRejectedDesignColumns,
    ExplicitMethodRefusalThroughMaster,
    CompatibleConversion,
    ForwardAffineConversion,
    InverseAffineConversion,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Dynamics(#[from] DynamicsError),
    #[error("network or subsystem failures: {0:?}")]
    Multiple(NEVec<DynamicsError>),
    #[error(transparent)]
    Solver(#[from] diffsol::DiffsolError),
    #[error("empty evaluation grid")]
    EmptyGrid,
    #[error("missing {0:?}")]
    Missing(Missing),
}

impl From<NEVec<DynamicsError>> for Failure {
    fn from(value: NEVec<DynamicsError>) -> Self { Self::Multiple(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn grid(instants: &[f64]) -> Result<Grid, Failure> { Ok(Grid::try_new(NEVec::try_from_vec(instants.iter().copied().map(Time::new::<second>).collect()).ok_or(Failure::EmptyGrid)?)?) }

fn thermal_network(nodes: &[Node], edges: &[(usize, usize, f64)]) -> Result<Network, NEVec<DynamicsError>> {
    Network::new(UnGraph::from_elements(nodes.iter().copied().map(|weight| Element::Node { weight }).chain(edges.iter().map(|&(source, target, conductance)| Element::Edge {
        source,
        target,
        weight: ThermalConductance::new::<watt_per_kelvin>(conductance),
    }))))
}

fn capacity(value: f64) -> Node { Node::Capacity(HeatCapacity::new::<joule_per_kelvin>(value)) }

fn temperatures(values: &[f64]) -> Vec<ThermodynamicTemperature> { values.iter().copied().map(ThermodynamicTemperature::new::<kelvin>).collect() }

fn precise() -> Options {
    Options {
        rtol: Some(1.0e-10),
        atol: Some(TemperatureInterval::new::<temperature_interval::kelvin>(1.0e-10)),
        sens_rtol: Some(1.0e-10),
        sens_atol: Some(TemperatureInterval::new::<temperature_interval::kelvin>(1.0e-10)),
        ..Options::default()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod lumped;
mod master;
mod ode;
mod units;
