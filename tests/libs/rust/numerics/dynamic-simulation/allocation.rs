use std::alloc::System;

use approx::assert_relative_eq;
use diffsol::{FaerVec, NonLinearOp as _, OdeEquations as _, Vector as _};
use nonempty_collections::NEVec;
use petgraph::data::{Element, FromElements as _};
use petgraph::graph::UnGraph;
use rasm_dynamic_simulation::{DynamicsError, Network, Node, Options, problem};
use rasm_testing::{CountingAlloc, Reallocation};
use uom::si::f64::{HeatCapacity, ThermalConductance, ThermodynamicTemperature, Time};
use uom::si::heat_capacity::joule_per_kelvin;
use uom::si::thermal_conductance::watt_per_kelvin;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Dynamics(#[from] DynamicsError),
    #[error("network failures: {0:?}")]
    Network(#[from] NEVec<DynamicsError>),
}

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn right_hand_side_writes_its_rates_without_allocating() -> Result<(), Failure> {
    let capacity = |joules| Element::Node { weight: Node::Capacity(HeatCapacity::new::<joule_per_kelvin>(joules)) };
    let edge = |source, target| Element::Edge { source, target, weight: ThermalConductance::new::<watt_per_kelvin>(1.0) };
    let network = Network::new(UnGraph::from_elements([capacity(0.0001), Element::Node { weight: Node::Boundary }, capacity(100.0), edge(0, 1), edge(2, 1)]))?;
    let initial = [280.0, 330.0, 290.0].map(ThermodynamicTemperature::new::<kelvin>);
    let plant = problem(&network, &initial, Time::new::<second>(0.0), |_, _| (), |_, _| (), Options::default())?;
    let context = *plant.context();
    let rhs = plant.eqn.rhs();
    let state = FaerVec::from_vec(vec![280.0, 290.0], context);
    let mut rates = FaerVec::from_element(2, 0.0, context);
    let tally = ALLOCATOR.measure(|| rhs.call_inplace(&state, 0.0, &mut rates));
    assert_eq!(tally.alloc_count, 0, "right-hand side evaluation allocated {} blocks", tally.alloc_count);
    assert_relative_eq!(rates.clone_as_vec().as_slice(), [500_000.0, 0.4].as_slice(), max_relative = 1.0e-12);
    Ok(())
}
