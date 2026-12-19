use core::cell::Cell;
use core::iter;
use core::ops::ControlFlow;
use core::sync::atomic::{AtomicBool, Ordering};

use itertools::Itertools as _;
use nalgebra::DMatrix;
use nonempty_collections::NEVec;
use petgraph::data::{Element, FromElements as _};
use petgraph::stable_graph::StableDiGraph;
use rasm_graphs::dependencies::cycles::{self, Block, Torn};
use uom::si::f64::Time;
use validated::Validated;

#[cfg(feature = "fmu")]
use crate::cosimulation::Fmu;
#[cfg(feature = "ode")]
use crate::lumped::Instance;
use crate::ports::{Causality, Connection, Endpoint, Kind, Port};
use crate::{DynamicsError, Grid, Stop, Trajectory};

// --- [MODELS] --------------------------------------------------------------------------

struct Reading {
    source: Endpoint,
    scale: f64,
    shift: f64,
    value: Cell<f64>,
}

#[derive(Default)]
struct Route<'reading> {
    inputs: Vec<usize>,
    incoming: Vec<&'reading Reading>,
    outputs: Vec<usize>,
    outgoing: Vec<(usize, &'reading Reading)>,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, derive_more::From)]
#[non_exhaustive]
pub enum Subsystem {
    #[cfg(feature = "fmu")]
    #[from(Fmu)]
    Fmu(Box<Fmu>),
    #[cfg(feature = "ode")]
    #[from(Instance)]
    Network(Box<Instance>),
}

impl AsRef<[Port]> for Subsystem {
    fn as_ref(&self) -> &[Port] {
        match self {
            #[cfg(feature = "fmu")]
            Self::Fmu(fmu) => (**fmu).as_ref(),
            #[cfg(feature = "ode")]
            Self::Network(instance) => (**instance).as_ref(),
        }
    }
}

impl Subsystem {
    pub fn set(&mut self, values: impl IntoIterator<Item = (usize, f64)>) -> Result<(), NEVec<DynamicsError>> {
        let (references, values): (Vec<_>, Vec<_>) = values.into_iter().unzip();
        references
            .iter()
            .filter(|&&reference| !self.as_ref().get(reference).is_some_and(|port| port.causality != Causality::Output))
            .map(|&reference| Err(DynamicsError::Reference { reference }))
            .collect::<Validated<(), _>>()
            .ok()?;
        self.write(&references, &values).map_err(NEVec::from)
    }

    fn write(&mut self, references: &[usize], values: &[f64]) -> Result<(), DynamicsError> {
        match self {
            #[cfg(feature = "fmu")]
            Self::Fmu(fmu) => fmu.set(references, values),
            #[cfg(feature = "ode")]
            Self::Network(instance) => {
                instance.set(references, values);
                Ok(())
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn trajectory(mut subsystems: Vec<Subsystem>, connections: &[Connection], grid: &Grid, probes: &[Endpoint], cancel: &AtomicBool) -> Result<(Trajectory, Vec<Connection>), NEVec<DynamicsError>> {
    fn pass(
        ordered: &[(usize, &Route<'_>)],
        scratch: &mut [Vec<f64>; 2],
        time: Time,
        mut act: impl FnMut(usize, &Route<'_>, &[f64], &mut [f64]) -> Result<ControlFlow<Option<Time>>, DynamicsError>,
    ) -> Result<Option<Stop>, DynamicsError> {
        let [inputs, outputs] = scratch;
        ordered
            .iter()
            .map(|&(index, route)| try {
                inputs.clear();
                inputs.extend(route.incoming.iter().map(|reading| reading.value.get()));
                outputs.resize(route.outputs.len(), 0.0);
                match act(index, route, inputs, outputs).map_err(failed(index, time))? {
                    ControlFlow::Break(reached) => Some(reached.map_or(Stop::Cancelled, |requested| Stop::Request { subsystem: index, time: requested })),
                    ControlFlow::Continue(()) => {
                        route.outgoing.iter().for_each(|&(slot, reading)| reading.value.set(reading.scale.mul_add(outputs[slot], reading.shift)));
                        None
                    }
                }
            })
            .find_map(Result::transpose)
            .transpose()
    }
    let port = |endpoint: Endpoint, causality: Causality| {
        subsystems
            .get(endpoint.subsystem)
            .and_then(|subsystem| subsystem.as_ref().iter().find(|port| port.reference == endpoint.reference && port.causality == causality))
            .ok_or(DynamicsError::Endpoint { endpoint, causality })
    };
    let couple = |connection @ Connection { source, target }: Connection| match Validated::from(port(source, Causality::Output)).map2(Validated::from(port(target, Causality::Input)), |exit, entry| {
        let (scale, shift) = exit.kind.conversion(entry.kind).ok_or_else(|| DynamicsError::Connection { connection, kinds: Box::new([exit.kind, entry.kind]) })?;
        Ok((target, Reading { source, scale, shift, value: Cell::new(f64::NAN) }, exit.start.map(|held| scale.mul_add(held, shift)).or(entry.start)))
    }) {
        Validated::Good(related) => Validated::from(related),
        Validated::Fail(refused) => Validated::Fail(refused),
    };
    let probe = |source: Endpoint| {
        port(source, Causality::Output).map(|exit| {
            let (scale, shift) = match exit.kind {
                Kind::Real(Some(unit)) => (unit.factor, unit.offset),
                Kind::Real(None) | Kind::Integer | Kind::Boolean => (1.0, 0.0),
            };
            Reading { source, scale, shift, value: Cell::new(f64::NAN) }
        })
    };
    let (couplings, recorded) = connections
        .iter()
        .copied()
        .map(couple)
        .collect::<Validated<Vec<_>, _>>()
        .map2(probes.iter().copied().map(probe).collect::<Validated<Vec<_>, _>>(), |couplings, recorded| (couplings, recorded))
        .ok()?;
    let Torn { evaluation, blocks } = cycles::tear(
        StableDiGraph::from_elements(iter::chain(
            subsystems.iter().map(|_| Element::Node { weight: () }),
            connections.iter().enumerate().map(|(index, connection)| Element::Edge { source: connection.source.subsystem, target: connection.target.subsystem, weight: index }),
        )),
        |_| (),
    );
    let late = blocks
        .into_iter()
        .flat_map(|Block { torn, .. }| torn)
        .map(|(_, _, index)| index)
        .sorted_unstable()
        .map(|index| {
            let connection = connections[index];
            let (_, reading, start) = &couplings[index];
            start.ok_or(DynamicsError::Start { connection }).inspect(|&value| reading.value.set(value)).map(|_| connection)
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    let mut routes = Vec::from_fn(subsystems.len(), |_| Route::default());
    couplings.iter().for_each(|(target, reading, _)| {
        let route = &mut routes[target.subsystem];
        route.inputs.push(target.reference);
        route.incoming.push(reading);
    });
    couplings
        .iter()
        .map(|(_, reading, _)| reading)
        .chain(&recorded)
        .sorted_unstable_by_key(|reading| (reading.source.subsystem, reading.source.reference))
        .chunk_by(|reading| (reading.source.subsystem, reading.source.reference))
        .into_iter()
        .for_each(|((subsystem, reference), readings)| {
            let route = &mut routes[subsystem];
            let slot = route.outputs.len();
            route.outputs.push(reference);
            route.outgoing.extend(readings.map(|reading| (slot, reading)));
        });
    let ordered = evaluation.nodes_iter().map(|node| (node.index(), &routes[node.index()])).collect::<Vec<_>>();
    let mut scratch = [Vec::new(), Vec::new()];
    let start = *grid.first();
    let mut times = vec![start];
    let outcome: Result<_, DynamicsError> = try {
        pass(&ordered, &mut scratch, start, |index, route, inputs, outputs| {
            match &mut subsystems[index] {
                #[cfg(feature = "fmu")]
                Subsystem::Fmu(fmu) => fmu.initialize(grid, (&route.inputs, inputs), (&route.outputs, outputs)),
                #[cfg(feature = "ode")]
                Subsystem::Network(instance) => instance.initialize(start, (&route.inputs, inputs), (&route.outputs, outputs)),
            }
            .map(ControlFlow::Continue)
        })?;
        let mut advance = subsystems
            .iter_mut()
            .map(|subsystem| {
                let step: Box<dyn FnMut(&Route<'_>, &[f64], &mut [f64], Time, Time) -> Result<ControlFlow<Option<Time>>, DynamicsError>> = match subsystem {
                    #[cfg(feature = "fmu")]
                    Subsystem::Fmu(fmu) => Box::new(move |route, inputs, outputs, time, next| fmu.step(time, next, cancel, (&route.inputs, inputs), (&route.outputs, outputs))),
                    #[cfg(feature = "ode")]
                    Subsystem::Network(instance) => {
                        let mut step = instance.stepper();
                        Box::new(move |route, inputs, outputs, _, next| step(&route.inputs, inputs, next, &route.outputs, outputs).map(ControlFlow::Continue))
                    }
                };
                step
            })
            .collect::<Vec<_>>();
        let observed = || recorded.iter().map(|reading| reading.value.get());
        let mut values = observed().collect::<Vec<_>>();
        let stop = grid
            .as_ref()
            .array_windows()
            .find_map(|&[time, next]| {
                let stepped = cancel
                    .load(Ordering::Relaxed)
                    .then_some(Stop::Cancelled)
                    .map_or_else(|| pass(&ordered, &mut scratch, time, |index, route, inputs, outputs| advance[index](route, inputs, outputs, time, next)), |stop| Ok(Some(stop)));
                match stepped.transpose() {
                    outcome @ Some(_) => outcome,
                    None => {
                        times.push(next);
                        values.extend(observed());
                        None
                    }
                }
            })
            .transpose()?;
        (values, stop)
    };
    let outcome = outcome.map_err(NEVec::from);
    #[cfg(feature = "fmu")]
    let outcome = {
        let reached = match &outcome {
            Ok((_, Some(Stop::Request { time, .. }))) => *time,
            Ok((_, None | Some(Stop::Root { .. } | Stop::Cancelled))) | Err(_) => times.last().copied().unwrap_or(start),
        };
        let terminated = ordered
            .iter()
            .map(|&(index, _)| {
                match &mut subsystems[index] {
                    Subsystem::Fmu(fmu) => fmu.terminate(),
                    #[cfg(feature = "ode")]
                    Subsystem::Network(_) => Ok(()),
                }
                .map_err(failed(index, reached))
            })
            .collect::<Validated<(), _>>()
            .ok();
        match (outcome, terminated) {
            (Ok(samples), Ok(())) => Ok(samples),
            (Ok(_), Err(errors)) | (Err(errors), Ok(())) => Err(errors),
            (Err(mut errors), Err(termination)) => {
                errors.extend(termination);
                Err(errors)
            }
        }
    };
    outcome.map(|(samples, stop)| {
        let values = DMatrix::from_vec(recorded.len(), times.len(), samples);
        (Trajectory { times, values, stop }, late)
    })
}

const fn failed(subsystem: usize, time: Time) -> impl Fn(DynamicsError) -> DynamicsError + Copy { move |source| DynamicsError::Subsystem { subsystem, time, source: Box::new(source) } }
