use core::f64::consts::TAU;
use core::sync::atomic::AtomicBool;
use core::{iter, mem};
use std::rc::Rc;

use diffsol::{
    FaerContext, FaerSparseMat, FaerVec, NonLinearOp as _, OdeEquations as _, OdeEquationsAdjoint, OdeEquationsImplicitAdjoint, OdeEquationsImplicitSens, OdeSolverProblem, Vector as _,
    VectorCommon as _,
};
use itertools::{Itertools as _, iproduct};
use nalgebra::DMatrix;
use nonempty_collections::{NEVec, nev};
use petgraph::data::{Element, FromElements as _};
use petgraph::graph::{EdgeIndex, NodeIndex, UnGraph};
use petgraph::visit::EdgeRef as _;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Allocation, Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_dynamic_simulation::master::{self, Subsystem};
use rasm_dynamic_simulation::ode::{self, Method};
use rasm_dynamic_simulation::{Connection, DynamicsError, Endpoint, Grid, Network, Node, Options, Parameter, Trajectory, instance, parameters, problem, steady};
use strum::{IntoStaticStr, VariantArray};
use uom::si::f64::{HeatCapacity, Power, TemperatureInterval, ThermalConductance, ThermodynamicTemperature, Time};
use uom::si::heat_capacity::joule_per_kelvin;
use uom::si::power::watt;
use uom::si::temperature_interval;
use uom::si::thermal_conductance::watt_per_kelvin;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;

use super::refused;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Solver {
    Tsit45,
    Bdf,
}

impl Solver {
    const fn method(self) -> Method {
        match self {
            Self::Tsit45 => Method::Tsit45,
            Self::Bdf => Method::Bdf,
        }
    }

    const fn stiffness(self) -> Stiffness {
        match self {
            Self::Tsit45 => Stiffness::Nonstiff,
            Self::Bdf => Stiffness::Stiff,
        }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Gradient {
    Forward,
    Adjoint,
}

#[derive(Clone, Copy, IntoStaticStr)]
#[strum(serialize_all = "kebab-case")]
enum Stiffness {
    Nonstiff,
    Stiff,
}

impl Stiffness {
    const fn coupling(self) -> f64 {
        match self {
            Self::Nonstiff => 0.8,
            Self::Stiff => 160.0,
        }
    }
}

#[derive(Clone, Copy)]
enum Layout {
    Single,
    Pair,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED: u64 = 0x6479_6e61_6d69_6373;
const HOUR: f64 = 3600.0;
const DAILY: f64 = TAU / (24.0 * HOUR);
const ANNUAL: f64 = TAU / (8760.0 * HOUR);
const NOON: f64 = 12.0 * HOUR;
const YEAR: u32 = 8760;
const DAY: u32 = 24;
const WEEK: u32 = 168;
const CYCLE: usize = 8;
const STEP_BUDGET: usize = 64;
const PERTURBATION: f64 = 1.0e-3;
const MODE_TOLERANCE: f64 = 2.0e-3;
const STATES: [usize; 2] = [17, 1000];
const PARAMETER_SETS: [usize; 2] = [8, 512];
const EXCHANGE_STEPS: [u32; 2] = [24, 168];
const EXCHANGE_CONDUCTANCE: f64 = 120.0;
const EXCHANGE_TAU: [f64; 2] = [8.0 * HOUR, 20.0 * HOUR];
const EXCHANGE_INITIAL: [f64; 2] = [300.0, 330.0];

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Room {
    layout: Layout,
    node: usize,
    capacity: f64,
    exterior: f64,
    interior: f64,
    mean: f64,
    difference: f64,
    gain: f64,
}

impl Room {
    fn new(stiffness: Stiffness, layout: Layout, index: usize) -> Self {
        let cycle = (index % CYCLE) as f64;
        let exterior = 10.0_f64.mul_add(cycle, 80.0);
        Self {
            layout,
            node: 2 * index + 1,
            capacity: exterior * HOUR * 3.0_f64.mul_add(cycle, 8.0),
            exterior,
            interior: exterior * stiffness.coupling(),
            mean: 0.1_f64.mul_add(cycle, 302.0),
            difference: match layout {
                Layout::Single => 0.0,
                Layout::Pair => 0.25_f64.mul_add(cycle, 3.0),
            },
            gain: 20.0_f64.mul_add(cycle, 200.0),
        }
    }

    const fn members(self) -> usize {
        match self.layout {
            Layout::Single => 1,
            Layout::Pair => 2,
        }
    }

    fn swing(self, time: f64) -> f64 {
        match self.layout {
            Layout::Single => 0.0,
            Layout::Pair => 150.0_f64.mul_add((DAILY * time).sin(), 100.0),
        }
    }

    fn initial(self) -> impl Iterator<Item = f64> { [self.mean + self.difference, self.mean - self.difference].into_iter().take(self.members()) }

    fn heat(self, time: f64, heats: &mut [Power]) {
        let swing = self.swing(time);
        iter::zip(&mut heats[self.node..], [self.gain + swing, self.gain - swing].into_iter().take(self.members())).for_each(|(held, gain)| *held = Power::new::<watt>(gain));
    }

    fn exact(self, time: f64) -> impl Iterator<Item = f64> {
        let exchange = 2.0_f64.mul_add(self.interior, self.exterior);
        let mean = mode(self.exterior / self.capacity, self.mean, 290.0 + self.gain / self.exterior, &[(DAILY, 8.0), (ANNUAL, 11.0)], time);
        let difference = match self.layout {
            Layout::Single => 0.0,
            Layout::Pair => mode(exchange / self.capacity, self.difference, 100.0 / exchange, &[(DAILY, 150.0 / exchange)], time),
        };
        [mean + difference, mean - difference].into_iter().take(self.members())
    }

    fn rates(self, time: f64, states: &[f64]) -> impl Iterator<Item = f64> {
        let (outdoor, swing, members) = (ambient(time), self.swing(time), self.members());
        [swing, -swing].into_iter().take(members).enumerate().map(move |(member, offset)| {
            let (temperature, other) = (states[member], states[(member + 1) % members]);
            self.exterior.mul_add(outdoor - temperature, self.interior.mul_add(other - temperature, self.gain + offset)) / self.capacity
        })
    }

    fn edges(self) -> impl Iterator<Item = (usize, usize, f64)> {
        (self.node..self.node + self.members()).map(move |node| (0, node, self.exterior)).chain(match self.layout {
            Layout::Single => None,
            Layout::Pair => Some((self.node, self.node + 1, self.interior)),
        })
    }
}

struct Exchange {
    networks: [Network; 2],
    grid: Grid,
    links: [Connection; 2],
    probes: [Endpoint; 2],
    subsystems: Vec<Subsystem>,
}

impl Exchange {
    fn new(hours: u32) -> Self {
        let networks = EXCHANGE_TAU.map(|tau| assembled([Node::Boundary, Node::Capacity(HeatCapacity::new::<joule_per_kelvin>(EXCHANGE_CONDUCTANCE * tau))], [(0, 1, EXCHANGE_CONDUCTANCE)]));
        let probes = [0, 1].map(|subsystem| Endpoint { subsystem, reference: 1 });
        Self {
            subsystems: Self::staged(&networks),
            networks,
            grid: grid(hours),
            links: [0, 1].map(|source| Connection { source: probes[source], target: Endpoint { subsystem: 1 - source, reference: 0 } }),
            probes,
        }
    }

    fn staged(networks: &[Network; 2]) -> Vec<Subsystem> {
        networks
            .iter()
            .enumerate()
            .map(|(index, network)| {
                must(instance(network.clone(), [EXCHANGE_INITIAL[1 - index], EXCHANGE_INITIAL[index]].map(ThermodynamicTemperature::new::<kelvin>).into(), Method::Bdf, precise())).into()
            })
            .collect()
    }
}

impl Clone for Exchange {
    fn clone(&self) -> Self { Self { networks: self.networks.clone(), grid: self.grid.clone(), subsystems: Self::staged(&self.networks), ..*self } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn ambient(time: f64) -> f64 { 8.0_f64.mul_add((DAILY * time).sin(), 11.0_f64.mul_add((ANNUAL * time).sin(), 290.0)) }

fn mode(rate: f64, initial: f64, equilibrium: f64, terms: &[(f64, f64)], time: f64) -> f64 {
    let particular = |at: f64| {
        equilibrium
            + terms
                .iter()
                .map(|&(frequency, amplitude)| {
                    let (sine, cosine) = (frequency * at).sin_cos();
                    amplitude * rate * rate.mul_add(sine, -frequency * cosine) / rate.mul_add(rate, frequency * frequency)
                })
                .sum::<f64>()
    };
    (initial - particular(0.0)).mul_add((-rate * time).exp(), particular(time))
}

fn rooms(stiffness: Stiffness, states: usize) -> Vec<Room> {
    let zones = states - 1;
    (0..zones / 2).map(|index| Room::new(stiffness, Layout::Pair, index)).chain((!zones.is_multiple_of(2)).then(|| Room::new(stiffness, Layout::Single, zones / 2))).collect()
}

fn assembled(nodes: impl IntoIterator<Item = Node>, edges: impl IntoIterator<Item = (usize, usize, f64)>) -> Network {
    must(
        Network::new(UnGraph::from_elements(nodes.into_iter().map(|weight| Element::Node { weight }).chain(edges.into_iter().map(|(source, target, conductance)| Element::Edge {
            source,
            target,
            weight: ThermalConductance::new::<watt_per_kelvin>(conductance),
        }))))
        .map_err(|errors| refused(&errors)),
    )
}

fn network(rooms: &[Room]) -> Network {
    assembled(
        iter::once(Node::Boundary).chain(rooms.iter().flat_map(|room| iter::repeat_n(Node::Capacity(HeatCapacity::new::<joule_per_kelvin>(room.capacity)), room.members()))),
        rooms.iter().flat_map(|room| room.edges()),
    )
}

fn held(network: Network) -> &'static Network { Box::leak(Box::new(network)) }

fn perturbed(network: &Network, probe: Parameter, factor: f64) -> Network {
    must(
        Network::new(network.graph.map(
            |node, &weight| match (probe, weight) {
                (Parameter::Capacity(target), Node::Capacity(capacity)) if target == node => Node::Capacity(capacity * factor),
                _ => weight,
            },
            |edge, &conductance| match probe {
                Parameter::Conductance(target) if target == edge => conductance * factor,
                Parameter::Conductance(_) | Parameter::Capacity(_) => conductance,
            },
        ))
        .map_err(|errors| refused(&errors)),
    )
}

fn grid(hours: u32) -> Grid { must(Grid::try_new(NEVec::from((Time::new::<second>(0.0), (1..=hours).map(|hour| Time::new::<second>(f64::from(hour) * HOUR)).collect())))) }

fn precise() -> Options { Options { rtol: Some(2.0e-9), atol: Some(TemperatureInterval::new::<temperature_interval::kelvin>(1.0e-7)), ..Options::default() } }

fn sensed() -> Options { Options { sensors: Some(nev![NodeIndex::new(1)]), ..precise() } }

fn outdoor(time: Time, temperatures: &mut [ThermodynamicTemperature]) { temperatures[0] = ThermodynamicTemperature::new::<kelvin>(ambient(time.get::<second>())); }

fn thermal(
    network: &Network,
    rooms: Vec<Room>,
    options: Options,
) -> Result<OdeSolverProblem<impl OdeEquationsImplicitSens<M = FaerSparseMat<f64>, V = FaerVec<f64>, T = f64, C = FaerContext> + OdeEquationsImplicitAdjoint + OdeEquationsAdjoint>, DynamicsError> {
    let initial = iter::once(ambient(0.0)).chain(rooms.iter().flat_map(|room| room.initial())).map(ThermodynamicTemperature::new::<kelvin>).collect::<Vec<_>>();
    problem(network, &initial, Time::new::<second>(0.0), outdoor, move |time: Time, heats: &mut [Power]| rooms.iter().for_each(|room| room.heat(time.get::<second>(), heats)), options)
}

fn terminal(trajectory: &Trajectory) -> DMatrix<f64> {
    let (rows, columns) = trajectory.values.shape();
    DMatrix::from_fn(rows, columns, |_, column| f64::from(column + 1 == columns))
}

fn differenced<P>((_, grid, network, rooms): &(P, Grid, &'static Network, Vec<Room>), derivative: impl Fn(usize) -> Option<f64>) -> Result<u64, Refused> {
    let reading = |network: &Network| -> Result<f64, Refused> {
        let solved = ode::trajectory(&thermal(network, rooms.clone(), sensed()).or_refuse("perturbed problem builds")?, Method::Bdf, grid).or_refuse("perturbed trajectory solves")?;
        solved.values.iter().last().copied().or_refuse("perturbed trajectory holds its last instant")
    };
    [Parameter::Conductance(EdgeIndex::new(0)), Parameter::Capacity(NodeIndex::new(1))]
        .into_iter()
        .map(|probe| {
            let (index, (_, nominal)) = parameters(network).enumerate().find(|(_, (parameter, _))| *parameter == probe).or_refuse("probed parameter belongs to the network")?;
            let [above, below] = [1.0 + PERTURBATION, 1.0 - PERTURBATION].map(|factor| reading(&perturbed(network, probe, factor)));
            let change = above? - below?;
            let slope = derivative(index).or_refuse("derivative covers every parameter")?;
            Refused::near(slope * 2.0 * PERTURBATION * nominal, change, 1.0e-2_f64.mul_add(change.abs(), 1.0e-5), "derivative matches the central difference").map(|()| slope)
        })
        .try_collect::<_, Vec<_>, _>()
        .map(|slopes| digest(slopes.iter().map(|slope| slope.to_le_bytes())))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let trajectories = iproduct!(Solver::VARIANTS, STATES).map(|(&solver, states)| {
        Case::new(
            Id::new("ode", solver.into(), Size::new(states.strict_cast::<u64>(), "states")),
            Throughput::Elements(states.strict_cast::<u64>()),
            move || {
                let (rooms, grid) = (rooms(solver.stiffness(), states), grid(YEAR));
                let expected = DMatrix::from_iterator(
                    states,
                    grid.len().get(),
                    grid.iter().flat_map(|time| {
                        let time = time.get::<second>();
                        iter::once(ambient(time)).chain(rooms.iter().flat_map(move |room| room.exact(time)))
                    }),
                );
                let mut annual = must(thermal(held(network(&rooms)), rooms, precise()));
                annual.ode_options.max_number_timesteps = grid.len().get() * STEP_BUDGET;
                (annual, solver.method(), grid, expected)
            },
            |(annual, method, grid, _)| ode::trajectory(annual, *method, grid),
            |(_, _, grid, expected), trajectory| {
                let trajectory = trajectory.as_ref().or_refuse("annual trajectory solves")?;
                let times: &[Time] = &trajectory.times;
                Refused::unless(trajectory.stop.is_none() && times == grid.as_ref(), "trajectory reaches every hourly instant")?;
                Refused::unless(trajectory.values.shape() == expected.shape(), "trajectory holds every node at every instant")?;
                iter::zip(trajectory.values.iter(), expected.iter()).try_for_each(|(&actual, &exact)| Refused::near(actual, exact, MODE_TOLERANCE, "trajectory follows the closed-form RC modes"))?;
                Ok(digest(trajectory.values.iter().map(|value| value.to_le_bytes())))
            },
        )
    });
    let gradients = iproduct!(Gradient::VARIANTS, STATES).map(|(&gradient, states)| {
        let (id, throughput) = (Id::new("ode-gradient", gradient.into(), Size::new(states.strict_cast::<u64>(), "states")), Throughput::Elements(states.strict_cast::<u64>()));
        let input = move || {
            let rooms = rooms(Stiffness::Stiff, states);
            let network = held(network(&rooms));
            (must(thermal(network, rooms.clone(), sensed())), grid(DAY), network, rooms)
        };
        match gradient {
            Gradient::Forward => Case::new(id, throughput, input, |(sensed, grid, _, _)| ode::sensitivities(sensed, Method::Bdf, grid), |fixture, output| {
                let (_, sensitivities) = output.as_ref().or_refuse("forward sensitivities solve")?;
                differenced(fixture, |index| sensitivities.get(index).and_then(|lane| lane.iter().last().copied()))
            }),
            Gradient::Adjoint => Case::new(
                id,
                throughput,
                input,
                |(sensed, grid, _, _)| ode::gradient(sensed, Method::Bdf, grid, None, |trajectory| vec![terminal(trajectory)]),
                |fixture, output| {
                    let (_, gradient) = output.as_ref().or_refuse("adjoint gradient solves")?;
                    differenced(fixture, |index| gradient.get((index, 0)).copied())
                },
            ),
        }
    });
    let sweeps = PARAMETER_SETS.into_iter().map(|sets| {
        Case::new(
            Id::new("ode-sweep", "parameters", Size::new(sets.strict_cast::<u64>(), "parameter-sets")),
            Throughput::Elements(sets.strict_cast::<u64>()),
            move || {
                let (rooms, mut rng) = (rooms(Stiffness::Stiff, STATES[0]), ChaCha8Rng::seed_from_u64(SEED));
                let network = network(&rooms);
                let nominal = parameters(&network).map(|(_, value)| value).collect::<Vec<_>>();
                let design = DMatrix::from_fn(nominal.len(), sets, |row, _| nominal[row] * rng.random_range(0.8..1.2));
                (network, rooms, grid(DAY), design)
            },
            |(network, rooms, grid, design)| ode::sweep(|| thermal(network, rooms.clone(), precise()), |scenario| ode::trajectory(scenario, Method::Bdf, grid), design.as_view()),
            |(network, rooms, grid, design), outputs| {
                Refused::equal(outputs.len(), design.ncols(), "sweep answers every parameter set")?;
                iter::zip(outputs, design.column_iter())
                    .map(|(output, scenario)| {
                        let swept = output.as_ref().or_refuse("swept trajectory solves")?;
                        let mut sequential = thermal(network, rooms.clone(), precise()).or_refuse("sequential problem builds")?;
                        sequential.eqn.set_params(&FaerVec::from_slice(scenario.as_slice(), *sequential.context()));
                        let reference = ode::trajectory(&sequential, Method::Bdf, grid).or_refuse("sequential trajectory solves")?;
                        Refused::unless(swept.values.shape() == reference.values.shape(), "sweep keeps the sequential shape")?;
                        iter::zip(swept.values.iter(), reference.values.iter())
                            .try_for_each(|(&actual, &expected)| Refused::near(actual, expected, 1.0e-9, "sweep matches the sequential trajectory"))
                            .map(|()| digest(swept.values.iter().map(|value| value.to_le_bytes())))
                    })
                    .try_collect::<_, Vec<_>, _>()
                    .map(|digests| digest(digests.iter().map(|value| value.to_le_bytes())))
            },
        )
        .pooled()
    });
    let balances = STATES.into_iter().map(|states| {
        Case::new(
            Id::new("steady-state", "two-zone", Size::new(states.strict_cast::<u64>(), "states")),
            Throughput::Elements(states.strict_cast::<u64>()),
            move || {
                let rooms = rooms(Stiffness::Stiff, states);
                (network(&rooms), rooms, Time::new::<second>(NOON))
            },
            |(network, rooms, time)| steady(network, *time, outdoor, |instant, heats: &mut [Power]| rooms.iter().for_each(|room| room.heat(instant.get::<second>(), heats))),
            |(network, rooms, time), temperatures| {
                let temperatures = temperatures.as_ref().or_refuse("steady state solves")?;
                let mut gains = vec![Power::new::<watt>(0.0); network.graph.node_count()];
                rooms.iter().for_each(|room| room.heat(time.get::<second>(), &mut gains));
                let kelvins = temperatures.iter().map(ThermodynamicTemperature::get::<kelvin>).collect::<Vec<_>>();
                Refused::equal(kelvins.len(), gains.len(), "steady state holds every node")?;
                Refused::near(kelvins[0], ambient(time.get::<second>()), 1.0e-12, "boundary holds the outdoor temperature")?;
                network.graph.node_indices().skip(1).try_for_each(|node| {
                    let flow = network
                        .graph
                        .edges(node)
                        .map(|edge| edge.weight().get::<watt_per_kelvin>() * 2.0_f64.mul_add(-kelvins[node.index()], kelvins[edge.source().index()] + kelvins[edge.target().index()]))
                        .sum::<f64>();
                    Refused::near(flow + gains[node.index()].get::<watt>(), 0.0, 1.0e-6, "heat balance closes at every zone")
                })?;
                Ok(digest(kelvins.iter().map(|value| value.to_le_bytes())))
            },
        )
    });
    let exchanges = EXCHANGE_STEPS.into_iter().map(|hours| {
        Case::mutating(
            Id::new("cosimulation", "two-zone", Size::new(u64::from(hours), "steps")),
            Throughput::Elements(u64::from(hours)),
            move || Exchange::new(hours),
            |exchange| master::trajectory(mem::take(&mut exchange.subsystems), &exchange.links, &exchange.grid, &exchange.probes, &AtomicBool::new(false)),
            |exchange, output| {
                let (trajectory, late) = output.as_ref().map_err(refused)?;
                let delayed = match late.as_slice() {
                    [connection] if exchange.links.contains(connection) => Ok(connection.source.subsystem),
                    _ => Err(Refused::from("master tears exactly one connection")),
                }?;
                let times: &[Time] = &trajectory.times;
                Refused::unless(trajectory.stop.is_none() && times == exchange.grid.as_ref(), "master reaches every communication instant")?;
                Refused::unless(trajectory.values.shape() == (2, times.len()), "master returns both probes at every instant")?;
                let (first, decay) = (1 - delayed, EXCHANGE_TAU.map(|tau| (-HOUR / tau).exp()));
                let exact = iter::successors(Some(EXCHANGE_INITIAL), |previous| {
                    let earlier = decay[first].mul_add(previous[first] - previous[delayed], previous[delayed]);
                    let later = decay[delayed].mul_add(previous[delayed] - earlier, earlier);
                    Some(match first {
                        0 => [earlier, later],
                        _ => [later, earlier],
                    })
                });
                iter::zip(trajectory.values.iter(), exact.flatten()).try_for_each(|(&actual, expected)| Refused::near(actual, expected, MODE_TOLERANCE, "master follows the staggered RC exchange"))?;
                Ok(digest(trajectory.values.iter().map(|value| value.to_le_bytes())))
            },
        )
    });
    let rates = STATES.into_iter().map(|states| {
        Case::mutating(
            Id::new("rhs", Stiffness::Stiff.into(), Size::new(states.strict_cast::<u64>(), "states")),
            Throughput::Elements(states.strict_cast::<u64>()),
            move || {
                let rooms = rooms(Stiffness::Stiff, states);
                let stiff = must(thermal(held(network(&rooms)), rooms.clone(), precise()));
                let context = *stiff.context();
                let samples = (0..=WEEK)
                    .map(|hour| {
                        let time = f64::from(hour) * HOUR;
                        (time, FaerVec::from_vec(rooms.iter().flat_map(|room| room.exact(time)).collect(), context), FaerVec::from_element(states - 1, 0.0, context))
                    })
                    .collect::<Vec<_>>();
                (Rc::new(stiff), samples, rooms)
            },
            |(stiff, samples, _)| {
                let rhs = stiff.eqn.rhs();
                samples.iter_mut().for_each(|(time, state, rates)| rhs.call_inplace(state, *time, rates));
            },
            |(_, samples, rooms), ()| {
                samples.iter().try_for_each(|(time, state, rates)| {
                    let (state, rates) = (state.inner().col_as_slice(0), rates.inner().col_as_slice(0));
                    Refused::equal(rates.len(), state.len(), "rates cover every free node")?;
                    iter::zip(rates, rooms.iter().flat_map(|room| room.rates(*time, &state[room.node - 1..])))
                        .try_for_each(|(&actual, expected)| Refused::near(actual, expected, 1.0e-10, "rates match the node-by-node heat balance"))
                })?;
                Ok(digest(samples.iter().flat_map(|(_, _, rates)| rates.inner().col_as_slice(0).iter().map(|rate| rate.to_le_bytes()))))
            },
        )
        .allocating(Allocation::Zero)
    });
    trajectories.chain(gradients).chain(sweeps).chain(balances).chain(exchanges).chain(rates)
}
