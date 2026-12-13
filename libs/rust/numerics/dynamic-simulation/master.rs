use core::cell::Cell;
use core::convert::identity;
use core::iter;
use core::ops::ControlFlow;
use core::sync::atomic::{AtomicBool, Ordering};

use itertools::{Either, Itertools as _};
use nalgebra::DMatrix;
use nonempty_collections::NEVec;
use petgraph::data::{Element, FromElements as _};
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use rasm_dependency_graph::cycles::{self, Block, Torn};
use uom::si::f64::Time;
use validated::Validated;

#[cfg(feature = "fmu")]
use crate::cosimulation::Fmu;
#[cfg(feature = "ode")]
use crate::lumped::Instance;
use crate::{Causality, Connection, DynamicsError, Endpoint, Grid, Kind, Port, Stop, Trajectory};

// --- [MODELS] --------------------------------------------------------------------------

struct Reading {
    source: Endpoint,
    scale: f64,
    shift: f64,
    value: Cell<f64>,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, derive_more::From)]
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
            Self::Network(instance) => instance.set(references, values),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn trajectory(subsystems: Vec<Subsystem>, connections: &[Connection], grid: &Grid, probes: &[Endpoint], cancel: &AtomicBool) -> Result<(Trajectory, Vec<Connection>), NEVec<DynamicsError>> {
    fn pass(
        ordered: &[(NodeIndex, (Vec<usize>, Vec<&Reading>), (Vec<usize>, Vec<&Reading>))],
        subsystems: &mut StableDiGraph<Subsystem, usize>,
        scratch: &mut [Vec<f64>; 2],
        time: Time,
        mut act: impl FnMut(&mut Subsystem, &[usize], &[f64]) -> Result<ControlFlow<Option<Time>>, DynamicsError>,
    ) -> Result<Option<Stop>, NEVec<DynamicsError>> {
        let [inputs, outputs] = scratch;
        ordered
            .iter()
            .map(|(node, (input_references, incoming), (output_references, outgoing))| try {
                let index = node.index();
                let (failure, subsystem) = (failed(index, time), &mut subsystems[*node]);
                inputs.clear();
                inputs.extend(incoming.iter().map(|reading| reading.value.get()));
                match act(subsystem, input_references, inputs).map_err(failure)? {
                    ControlFlow::Break(reached) => Some(reached.map_or(Stop::Cancelled, |time| Stop::Request { subsystem: index, time })),
                    ControlFlow::Continue(()) => {
                        match subsystem {
                            #[cfg(feature = "fmu")]
                            Subsystem::Fmu(fmu) => {
                                outputs.resize(output_references.len(), 0.0);
                                fmu.get(output_references, outputs)
                            }
                            #[cfg(feature = "ode")]
                            Subsystem::Network(instance) => {
                                outputs.clear();
                                instance.get(output_references).try_for_each(|reading| reading.map(|value| outputs.push(value)))
                            }
                        }
                        .map_err(failure)?;
                        iter::zip(outgoing, &*outputs).for_each(|(reading, &value)| reading.value.set(reading.scale.mul_add(value, reading.shift)));
                        None
                    }
                }
            })
            .find_map(Result::transpose)
            .transpose()
            .map_err(NEVec::from)
    }
    let port = |endpoint: Endpoint, causality: Causality| {
        subsystems
            .get(endpoint.subsystem)
            .and_then(|subsystem| subsystem.as_ref().iter().find(|port| port.reference == endpoint.reference && port.causality == causality))
            .ok_or(DynamicsError::Endpoint { endpoint, causality })
    };
    let couple = |connection @ Connection { source, target }: Connection| match Validated::from(port(source, Causality::Output)).map2(Validated::from(port(target, Causality::Input)), |exit, entry| {
        exit.kind
            .conversion(entry.kind)
            .map(|(scale, shift)| (target, Reading { source, scale, shift, value: Cell::new(f64::NAN) }, exit.start.map(|held| scale.mul_add(held, shift)).or(entry.start)))
            .ok_or_else(|| DynamicsError::Connection { connection, kinds: Box::new([exit.kind, entry.kind]) })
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
            subsystems.into_iter().map(|weight| Element::Node { weight }),
            connections.iter().enumerate().map(|(index, connection)| Element::Edge { source: connection.source.subsystem, target: connection.target.subsystem, weight: index }),
        )),
        |_| (),
    );
    let late = blocks
        .into_iter()
        .flat_map(|Block { torn, .. }| torn)
        .map(|(_, _, index)| index)
        .sorted_unstable()
        .filter_map(|index| Some((connections.get(index).copied()?, couplings.get(index)?)))
        .map(|(connection, (_, reading, start))| start.ok_or(DynamicsError::Start { connection }).map(|value| reading.value.set(value)).map(|()| connection))
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    let ordered = evaluation
        .nodes_iter()
        .map(|node| {
            let index = node.index();
            (
                node,
                couplings.iter().filter(|(target, _, _)| target.subsystem == index).map(|(target, reading, _)| (target.reference, reading)).unzip(),
                couplings.iter().map(|(_, reading, _)| reading).chain(&recorded).filter(|reading| reading.source.subsystem == index).map(|reading| (reading.source.reference, reading)).unzip(),
            )
        })
        .collect::<Vec<_>>();
    let mut graph = evaluation.into_inner();
    let mut scratch = [Vec::new(), Vec::new()];
    let start = *grid.first();
    pass(&ordered, &mut graph, &mut scratch, start, |subsystem, _, _| {
        match subsystem {
            #[cfg(feature = "fmu")]
            Subsystem::Fmu(fmu) => fmu.initialize(grid),
            #[cfg(feature = "ode")]
            Subsystem::Network(instance) => instance.initialize(start),
        }
        .map(ControlFlow::Continue)
    })?;
    pass(&ordered, &mut graph, &mut scratch, start, |subsystem, references, inputs| {
        subsystem.write(references, inputs)?;
        match subsystem {
            #[cfg(feature = "fmu")]
            Subsystem::Fmu(fmu) => fmu.exit(),
            #[cfg(feature = "ode")]
            Subsystem::Network(instance) => instance.initialize(start),
        }
        .map(ControlFlow::Continue)
    })?;
    let observed = || recorded.iter().map(|reading| reading.value.get()).collect::<Vec<_>>();
    let initial = (start, observed());
    let (stops, steps): (Vec<Stop>, Vec<(Time, Vec<f64>)>) = grid
        .as_ref()
        .array_windows()
        .map(|&[time, next]| {
            cancel.load(Ordering::Relaxed).then_some(Stop::Cancelled).map_or_else(
                || {
                    pass(&ordered, &mut graph, &mut scratch, time, |subsystem, references, inputs| {
                        subsystem.write(references, inputs)?;
                        match subsystem {
                            #[cfg(feature = "fmu")]
                            Subsystem::Fmu(fmu) => fmu.step(time, next - time, cancel),
                            #[cfg(feature = "ode")]
                            Subsystem::Network(instance) => instance.step(time, next).map(|()| ControlFlow::Continue(())),
                        }
                    })
                    .map(|requested| requested.map_or_else(|| Either::Right((next, observed())), Either::Left))
                },
                |stop| Ok(Either::Left(stop)),
            )
        })
        .take_while_inclusive(|outcome| matches!(outcome, Ok(Either::Right(_))))
        .process_results(|outcomes| outcomes.partition_map(identity))?;
    let (stop, reached) = (stops.first().copied(), steps.last().map_or(start, |&(next, _)| next));
    let (times, columns): (Vec<Time>, Vec<Vec<f64>>) = iter::once(initial).chain(steps).unzip();
    ordered
        .iter()
        .map(|(node, _, _)| {
            match &mut graph[*node] {
                #[cfg(feature = "fmu")]
                Subsystem::Fmu(fmu) => fmu.terminate(),
                #[cfg(feature = "ode")]
                Subsystem::Network(_) => Ok(()),
            }
            .map_err(failed(node.index(), reached))
        })
        .collect::<Validated<(), _>>()
        .ok()?;
    let values = DMatrix::from_vec(recorded.len(), times.len(), columns.concat());
    Ok((Trajectory { times, values, stop }, late))
}

const fn failed(subsystem: usize, time: Time) -> impl Fn(DynamicsError) -> DynamicsError + Copy { move |source| DynamicsError::Subsystem { subsystem, time, source: Box::new(source) } }
