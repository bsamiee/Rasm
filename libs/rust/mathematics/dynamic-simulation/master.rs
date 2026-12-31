use core::iter;
use core::ops::{ControlFlow, Range};
use core::sync::atomic::{AtomicBool, Ordering};
use std::collections::HashMap;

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
use crate::ports::{Causality, Connection, Endpoint, Port};
use crate::{DynamicsError, Grid, Stop, Trajectory};

// --- [TYPES] ---------------------------------------------------------------------------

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

impl Subsystem {
    pub fn set(&mut self, values: impl IntoIterator<Item = (usize, f64)>) -> Result<(), NEVec<DynamicsError>> {
        let ports = self.as_ref();
        let (references, values) = values
            .into_iter()
            .map(|(reference, value)| ports.get(reference).is_some_and(|port| port.causality != Causality::Output).then_some((reference, value)).ok_or(DynamicsError::Reference { reference }))
            .collect::<Validated<(Vec<_>, Vec<_>), _>>()
            .ok()?;
        match self {
            #[cfg(feature = "fmu")]
            Self::Fmu(fmu) => fmu.set(&references, &values).map_err(NEVec::from),
            #[cfg(feature = "ode")]
            Self::Network(instance) => {
                instance.set(&references, &values);
                Ok(())
            }
        }
    }

    fn port(&self, reference: usize, causality: Causality) -> Option<&Port> {
        let direct = || self.as_ref().get(reference).filter(|port| port.causality == causality);
        match self {
            #[cfg(feature = "fmu")]
            Self::Fmu(_) => direct(),
            #[cfg(feature = "ode")]
            Self::Network(instance) => match causality {
                Causality::Output => instance.output(reference),
                Causality::Input | Causality::Parameter => direct(),
            },
        }
    }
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

struct Reading {
    slot: usize,
    scale: f64,
    shift: f64,
}

impl Reading {
    const fn sample(&self, values: &[f64]) -> f64 { self.scale.mul_add(values[self.slot], self.shift) }
}

#[derive(Default)]
struct Route {
    inputs: Vec<usize>,
    readings: Vec<(Reading, Option<f64>)>,
    outputs: Vec<usize>,
    slots: Range<usize>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn trajectory(mut subsystems: Vec<Subsystem>, connections: &[Connection], grid: &Grid, probes: &[Endpoint], cancel: &AtomicBool) -> Result<(Trajectory, Vec<Connection>), NEVec<DynamicsError>> {
    let (ordered, recorded, late, slots) = route(&subsystems, connections, probes)?;
    let mut published = vec![f64::NAN; slots];
    let mut incoming = Vec::with_capacity(ordered.iter().map(|(_, route)| route.inputs.len()).max().unwrap_or_default());
    let start = *grid.first();
    let mut times = vec![start];
    let outcome: Result<_, DynamicsError> = try {
        exchange(
            &ordered,
            &mut incoming,
            &mut published,
            start,
            |reading, initial, output| initial.unwrap_or_else(|| reading.sample(output)),
            |index, route, inputs, outputs| {
                match &mut subsystems[index] {
                    #[cfg(feature = "fmu")]
                    Subsystem::Fmu(fmu) => fmu.initialize(grid, (&route.inputs, inputs), (&route.outputs, outputs)),
                    #[cfg(feature = "ode")]
                    Subsystem::Network(instance) => instance.initialize(start, (&route.inputs, inputs), (&route.outputs, outputs)),
                }
                .map(ControlFlow::Continue)
            },
        )?;

        let mut advance = subsystems
            .iter_mut()
            .map(|subsystem| {
                let step: Box<dyn FnMut(&Route, &[f64], &mut [f64], Time, Time) -> Result<ControlFlow<Option<Time>>, DynamicsError>> = match subsystem {
                    #[cfg(feature = "fmu")]
                    Subsystem::Fmu(fmu) => Box::new(move |_, inputs, outputs, time, next| fmu.step(time, next, cancel, inputs, outputs)),
                    #[cfg(feature = "ode")]
                    Subsystem::Network(instance) => {
                        let mut step = instance.stepper();
                        Box::new(move |route, inputs, outputs, _, next| step(&route.inputs, inputs, next, &route.outputs, outputs).map(ControlFlow::Continue))
                    }
                };
                step
            })
            .collect::<Vec<_>>();
        let mut values = recorded.iter().map(|reading| reading.sample(&published)).collect::<Vec<_>>();
        let stop = grid
            .as_ref()
            .array_windows()
            .find_map(|&[time, next]| {
                let stepped = cancel.load(Ordering::Relaxed).then_some(Stop::Cancelled).map_or_else(
                    || {
                        exchange(
                            &ordered,
                            &mut incoming,
                            &mut published,
                            time,
                            |reading, _, output| reading.sample(output),
                            |index, route, inputs, outputs| advance[index](route, inputs, outputs, time, next),
                        )
                    },
                    |stop| Ok(Some(stop)),
                );
                match stepped.transpose() {
                    outcome @ Some(_) => outcome,
                    None => {
                        times.push(next);
                        values.extend(recorded.iter().map(|reading| reading.sample(&published)));
                        None
                    }
                }
            })
            .transpose()?;
        (values, stop)
    };

    let outcome = Validated::from(outcome);
    #[cfg(feature = "fmu")]
    let outcome = {
        let reached = match &outcome {
            Validated::Good((_, Some(Stop::Request { time, .. }))) => *time,
            Validated::Good((_, None | Some(Stop::Root { .. } | Stop::Cancelled))) | Validated::Fail(_) => *times.last().unwrap_or(&start),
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
            .collect::<Validated<(), _>>();
        outcome.map2(terminated, |sampled, ()| sampled)
    };

    outcome.ok().map(|(samples, stop)| {
        let values = DMatrix::from_vec(recorded.len(), times.len(), samples);
        (Trajectory { times, values, stop }, late)
    })
}

fn route(subsystems: &[Subsystem], connections: &[Connection], probes: &[Endpoint]) -> Result<(Vec<(usize, Route)>, Vec<Reading>, Vec<Connection>, usize), NEVec<DynamicsError>> {
    let port =
        |endpoint @ Endpoint { subsystem, reference }, causality| subsystems.get(subsystem).and_then(|model| model.port(reference, causality)).ok_or(DynamicsError::Endpoint { endpoint, causality });
    let couple = |connection @ Connection { source, target }: Connection| match Validated::from(port(source, Causality::Output)).map2(Validated::from(port(target, Causality::Input)), |exit, entry| {
        let conversion = exit.kind.conversion(entry.kind).ok_or_else(|| DynamicsError::Connection { connection, kinds: Box::new([exit.kind, entry.kind]) })?;
        Ok((exit, entry, conversion, None))
    }) {
        Validated::Good(related) => Validated::from(related),
        Validated::Fail(refused) => Validated::Fail(refused),
    };
    let (mut couplings, observed) = connections
        .iter()
        .copied()
        .map(couple)
        .collect::<Validated<Vec<_>, _>>()
        .map2(probes.iter().copied().map(|endpoint| port(endpoint, Causality::Output)).collect::<Validated<Vec<_>, _>>(), |couplings, observed| (couplings, observed))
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
            let (exit, entry, (scale, shift), start) = &mut couplings[index];
            exit.start.map(|value| scale.mul_add(value, *shift)).or(entry.start).ok_or(DynamicsError::Start { connection }).map(|value| {
                *start = Some(value);
                connection
            })
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;

    let mut routes = Vec::from_fn(subsystems.len(), |_| Route::default());
    let slots = connections
        .iter()
        .map(|connection| connection.source)
        .chain(probes.iter().copied())
        .sorted_unstable()
        .dedup()
        .enumerate()
        .map(|(slot, endpoint)| {
            let route = &mut routes[endpoint.subsystem];
            route.slots = slot - route.outputs.len()..slot + 1;
            route.outputs.push(endpoint.reference);
            (endpoint, slot)
        })
        .collect::<HashMap<_, _>>();

    iter::zip(connections, couplings).for_each(|(connection, (_, _, (scale, shift), start))| {
        let route = &mut routes[connection.target.subsystem];
        route.inputs.push(connection.target.reference);
        route.readings.push((Reading { slot: slots[&connection.source], scale, shift }, start));
    });
    let recorded = iter::zip(probes, observed)
        .map(|(endpoint, output)| {
            let (scale, shift) = output.kind.base_conversion();
            Reading { slot: slots[endpoint], scale, shift }
        })
        .collect();
    let ordered = evaluation
        .nodes_iter()
        .map(|node| {
            let index = node.index();
            (index, core::mem::take(&mut routes[index]))
        })
        .collect();
    Ok((ordered, recorded, late, slots.len()))
}

fn exchange(
    ordered: &[(usize, Route)],
    inputs: &mut Vec<f64>,
    outputs: &mut [f64],
    time: Time,
    mut read: impl FnMut(&Reading, Option<f64>, &[f64]) -> f64,
    mut act: impl FnMut(usize, &Route, &[f64], &mut [f64]) -> Result<ControlFlow<Option<Time>>, DynamicsError>,
) -> Result<Option<Stop>, DynamicsError> {
    ordered
        .iter()
        .map(|(index, route)| {
            inputs.clear();
            inputs.extend(route.readings.iter().map(|(reading, start)| read(reading, *start, outputs)));
            let outcome = act(*index, route, inputs, &mut outputs[route.slots.clone()]).map_err(failed(*index, time))?;
            Ok(match outcome {
                ControlFlow::Break(Some(requested)) => Some(Stop::Request { subsystem: *index, time: requested }),
                ControlFlow::Break(None) => Some(Stop::Cancelled),
                ControlFlow::Continue(()) => None,
            })
        })
        .find_map(Result::transpose)
        .transpose()
}

const fn failed(subsystem: usize, time: Time) -> impl Fn(DynamicsError) -> DynamicsError + Copy { move |source| DynamicsError::Subsystem { subsystem, time, source: Box::new(source) } }
