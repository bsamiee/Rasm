#![feature(deref_patterns)]

use nonempty_collections::NEVec;
use petgraph::data::{Element, FromElements as _};
use petgraph::graph::UnGraph;
use rasm_dynamic_simulation::lumped::{Network, Node, Options};
use rasm_dynamic_simulation::{DynamicsError, Grid};
use uom::si::f64::{HeatCapacity, TemperatureInterval, ThermalConductance, ThermodynamicTemperature, Time};
use uom::si::heat_capacity::joule_per_kelvin;
use uom::si::temperature_interval;
use uom::si::thermal_conductance::watt_per_kelvin;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn grid(instants: impl IntoIterator<Item = f64>) -> Result<Grid, Failure> {
    Grid::try_new(NEVec::try_from_vec(instants.into_iter().map(Time::new::<second>).collect()).ok_or(Failure::EmptyGrid)?).map_err(Failure::from)
}

fn thermal_network(nodes: impl IntoIterator<Item = Node>, edges: impl IntoIterator<Item = (usize, usize, f64)>) -> Result<Network, NEVec<DynamicsError>> {
    Network::new(UnGraph::from_elements(nodes.into_iter().map(|weight| Element::Node { weight }).chain(edges.into_iter().map(|(source, target, conductance)| Element::Edge {
        source,
        target,
        weight: ThermalConductance::new::<watt_per_kelvin>(conductance),
    }))))
}

fn capacity(value: f64) -> Node { Node::Capacity(HeatCapacity::new::<joule_per_kelvin>(value)) }

fn rc_network(heat_capacity: f64, conductance: f64) -> Result<Network, NEVec<DynamicsError>> { thermal_network([Node::Boundary, capacity(heat_capacity)], [(0, 1, conductance)]) }

fn temperatures<const N: usize>(values: [f64; N]) -> [ThermodynamicTemperature; N] { values.map(ThermodynamicTemperature::new::<kelvin>) }

fn precise() -> Options {
    let tolerance = 1.0e-10;
    let absolute = TemperatureInterval::new::<temperature_interval::kelvin>(tolerance);
    Options { rtol: Some(tolerance), atol: Some(absolute), sens_rtol: Some(tolerance), sens_atol: Some(absolute), ..Options::default() }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod errors;
mod lumped;
mod master;
mod ode;
mod units;
