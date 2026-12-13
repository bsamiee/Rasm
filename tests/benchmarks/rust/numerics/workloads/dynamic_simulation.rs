use core::f64::consts::TAU;
use core::iter;
use core::sync::atomic::AtomicBool;
use std::collections::HashMap;
use std::sync::LazyLock;

use diffsol::{
    FaerContext, FaerSparseMat, FaerVec, NonLinearOp as _, OdeEquations as _, OdeEquationsAdjoint, OdeEquationsImplicitAdjoint, OdeEquationsImplicitSens, OdeSolverProblem, Vector as _,
    VectorCommon as _,
};
use itertools::iproduct;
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
use rasm_dynamic_simulation::{Connection, DynamicsError, Endpoint, Grid, Network, Node, Options, Parameter, Port, Trajectory, fmu, instance, parameters, problem, steady};
use strum::{IntoStaticStr, VariantArray};
use uom::si::f64::{HeatCapacity, Power, TemperatureInterval, ThermalConductance, ThermodynamicTemperature, Time};
use uom::si::heat_capacity::joule_per_kelvin;
use uom::si::power::watt;
use uom::si::temperature_interval;
use uom::si::thermal_conductance::watt_per_kelvin;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;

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

#[derive(Clone, Copy, PartialEq, Eq, Hash, IntoStaticStr, VariantArray)]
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

#[derive(Clone, Copy)]
enum Wiring {
    Direct,
    Fmu,
}

impl Wiring {
    const fn method(self) -> Method {
        match self {
            Self::Direct => Method::Bdf,
            Self::Fmu => Method::Tsit45,
        }
    }

    fn links(self) -> Vec<Connection> {
        let zones = [0, 1].map(|zone| (Endpoint { subsystem: zone, reference: 1 }, Endpoint { subsystem: 1 - zone, reference: 0 }));
        match self {
            Self::Direct => zones.map(|(source, target)| Connection { source, target }).into(),
            Self::Fmu => {
                let wire = must(fmu(FEEDTHROUGH, None));
                let ports: &[Port] = wire.as_ref();
                let [entry, exit] = ["Float64_continuous_input", "Float64_continuous_output"]
                    .map(|name| must(ports.iter().find(|port| port.name == name).or_refuse("feedthrough FMU exposes its continuous real ports")).reference);
                iter::zip(2.., zones)
                    .flat_map(|(subsystem, (source, target))| {
                        [Connection { source, target: Endpoint { subsystem, reference: entry } }, Connection { source: Endpoint { subsystem, reference: exit }, target }]
                    })
                    .collect()
            }
        }
    }

    fn wires(self) -> impl Iterator<Item = Subsystem> {
        let count = match self {
            Self::Direct => 0,
            Self::Fmu => 2,
        };
        iter::repeat_with(|| must(fmu(FEEDTHROUGH, None)).into()).take(count)
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED: u64 = 0x6479_6E61_6D69_6373;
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
const STATES: [usize; 2] = [9, 1000];
const PARAMETER_SETS: [usize; 2] = [8, 800];
const EXCHANGE_STEPS: [u32; 2] = [12, 1200];
const EXCHANGE_HOURS: [u32; 2] = [1, 100];
const MINUTE: f64 = 60.0;
const MINUTES: u32 = 60;
const FEEDTHROUGH: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/fixtures/Feedthrough.fmu");
const EXCHANGE_CONDUCTANCE: f64 = 120.0;
const EXCHANGE_TAU: [f64; 2] = [8.0 * HOUR, 20.0 * HOUR];
const EXCHANGE_INITIAL: [f64; 2] = [300.0, 330.0];

static PLANTS: LazyLock<HashMap<(Stiffness, usize), Plant>> =
    LazyLock::new(|| iproduct!(Stiffness::VARIANTS, STATES).map(|(&stiffness, states)| ((stiffness, states), Plant::new(stiffness, states))).collect());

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

struct Plant {
    rooms: Vec<Room>,
    network: Network,
}

impl Plant {
    fn new(stiffness: Stiffness, states: usize) -> Self {
        let zones = states - 1;
        let rooms =
            (0..zones / 2).map(|index| Room::new(stiffness, Layout::Pair, index)).chain((!zones.is_multiple_of(2)).then(|| Room::new(stiffness, Layout::Single, zones / 2))).collect::<Vec<_>>();
        let network = assembled(
            iter::once(Node::Boundary).chain(rooms.iter().flat_map(|room| iter::repeat_n(Node::Capacity(HeatCapacity::new::<joule_per_kelvin>(room.capacity)), room.members()))),
            rooms.iter().flat_map(|room| room.edges()),
        );
        Self { rooms, network }
    }
}

struct Exchange {
    wiring: Wiring,
    step: f64,
    networks: [Network; 2],
    grid: Grid,
    links: Vec<Connection>,
    probes: [Endpoint; 2],
}

impl Exchange {
    fn new(wiring: Wiring, step: f64, steps: u32) -> Self {
        Self {
            wiring,
            step,
            networks: EXCHANGE_TAU.map(|tau| assembled([Node::Boundary, Node::Capacity(HeatCapacity::new::<joule_per_kelvin>(EXCHANGE_CONDUCTANCE * tau))], [(0, 1, EXCHANGE_CONDUCTANCE)])),
            grid: grid(step, steps),
            links: wiring.links(),
            probes: [0, 1].map(|subsystem| Endpoint { subsystem, reference: 1 }),
        }
    }

    fn subsystems(&self) -> Vec<Subsystem> {
        self.networks
            .iter()
            .enumerate()
            .map(|(zone, network)| {
                must(instance(network.clone(), [EXCHANGE_INITIAL[1 - zone], EXCHANGE_INITIAL[zone]].map(ThermodynamicTemperature::new::<kelvin>).into(), self.wiring.method(), precise())).into()
            })
            .chain(self.wiring.wires())
            .collect()
    }

    fn advanced(&self, subsystems: Vec<Subsystem>) -> Result<(Trajectory, Vec<Connection>), NEVec<DynamicsError>> {
        master::trajectory(subsystems, &self.links, &self.grid, &self.probes, &AtomicBool::new(false))
    }

    fn staggered(&self, output: &Result<(Trajectory, Vec<Connection>), NEVec<DynamicsError>>) -> Result<u64, Refused> {
        let (trajectory, late) = output.as_ref().map_err(|errors| Refused::joined("master advances both zones", errors))?;
        let delayed = match late.as_slice() {
            [torn] => self.links.iter().position(|link| link == torn).map(|index| index * 2 / self.links.len()),
            _ => None,
        }
        .or_refuse("master tears exactly one connection")?;
        let times: &[Time] = &trajectory.times;
        Refused::unless(trajectory.stop.is_none() && times == self.grid.as_ref(), "master reaches every communication instant")?;
        Refused::unless(trajectory.values.shape() == (2, times.len()), "master returns both probes at every instant")?;
        let (first, decay) = (1 - delayed, EXCHANGE_TAU.map(|tau| (-self.step / tau).exp()));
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
    }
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

fn assembled(nodes: impl IntoIterator<Item = Node>, edges: impl IntoIterator<Item = (usize, usize, f64)>) -> Network {
    must(
        Network::new(UnGraph::from_elements(nodes.into_iter().map(|weight| Element::Node { weight }).chain(edges.into_iter().map(|(source, target, conductance)| Element::Edge {
            source,
            target,
            weight: ThermalConductance::new::<watt_per_kelvin>(conductance),
        }))))
        .map_err(|errors| Refused::joined("plant network assembles", errors)),
    )
}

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
        .map_err(|errors| Refused::joined("perturbed network assembles", errors)),
    )
}

fn grid(step: f64, steps: u32) -> Grid { must(Grid::try_new(NEVec::from((Time::new::<second>(0.0), (1..=steps).map(|index| Time::new::<second>(f64::from(index) * step)).collect())))) }

fn precise() -> Options { Options { rtol: Some(2.0e-9), atol: Some(TemperatureInterval::new::<temperature_interval::kelvin>(1.0e-7)), ..Options::default() } }

fn sensed() -> Options { Options { sensors: Some(nev![NodeIndex::new(1)]), ..precise() } }

fn outdoor(time: Time, temperatures: &mut [ThermodynamicTemperature]) { temperatures[0] = ThermodynamicTemperature::new::<kelvin>(ambient(time.get::<second>())); }

fn thermal<'plant>(
    network: &'plant Network,
    rooms: &'plant [Room],
    options: Options,
) -> Result<OdeSolverProblem<impl OdeEquationsImplicitSens<M = FaerSparseMat<f64>, V = FaerVec<f64>, T = f64, C = FaerContext> + OdeEquationsImplicitAdjoint + OdeEquationsAdjoint>, DynamicsError> {
    let initial = iter::once(ambient(0.0)).chain(rooms.iter().flat_map(|room| room.initial())).map(ThermodynamicTemperature::new::<kelvin>).collect::<Vec<_>>();
    problem(network, &initial, Time::new::<second>(0.0), outdoor, move |time: Time, heats: &mut [Power]| rooms.iter().for_each(|room| room.heat(time.get::<second>(), heats)), options)
}

fn terminal(trajectory: &Trajectory) -> DMatrix<f64> {
    let (rows, columns) = trajectory.values.shape();
    DMatrix::from_fn(rows, columns, |_, column| f64::from(column + 1 == columns))
}

fn differenced<P>((_, grid, plant): &(P, Grid, &Plant), derivative: impl Fn(usize) -> Option<f64>) -> Result<u64, Refused> {
    let reading = |network: &Network| -> Result<f64, Refused> {
        let solved = ode::trajectory(&thermal(network, &plant.rooms, sensed()).or_refuse("perturbed problem builds")?, Method::Bdf, grid).or_refuse("perturbed trajectory solves")?;
        solved.values.iter().next_back().copied().or_refuse("perturbed trajectory holds its last instant")
    };
    [Parameter::Conductance(EdgeIndex::new(0)), Parameter::Capacity(NodeIndex::new(1))]
        .into_iter()
        .map(|probe| {
            let (index, (_, nominal)) = parameters(&plant.network).enumerate().find(|(_, (parameter, _))| *parameter == probe).or_refuse("probed parameter belongs to the network")?;
            let [above, below] = [1.0 + PERTURBATION, 1.0 - PERTURBATION].map(|factor| reading(&perturbed(&plant.network, probe, factor)));
            let change = above? - below?;
            let slope = derivative(index).or_refuse("derivative covers every parameter")?;
            Refused::near(slope * 2.0 * PERTURBATION * nominal, change, 1.0e-2_f64.mul_add(change.abs(), 1.0e-5), "derivative matches the central difference").map(|()| slope)
        })
        .try_collect::<Vec<_>>()
        .map(|slopes| digest(slopes.iter().map(|slope| slope.to_le_bytes())))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let trajectories = iproduct!(Solver::VARIANTS, STATES).map(|(&solver, states)| {
        Case::new(
            Id::new("ode", solver.into(), Size::new(states.strict_cast::<u64>(), "states")),
            Throughput::Elements(states.strict_cast::<u64>()),
            move || {
                let (plant, grid) = (&PLANTS[&(solver.stiffness(), states)], grid(HOUR, YEAR));
                let expected = DMatrix::from_iterator(
                    states,
                    grid.len().get(),
                    grid.iter().flat_map(|time| {
                        let time = time.get::<second>();
                        iter::once(ambient(time)).chain(plant.rooms.iter().flat_map(move |room| room.exact(time)))
                    }),
                );
                let mut annual = must(thermal(&plant.network, &plant.rooms, precise()));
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
        .concurrent()
    });
    let gradients = iproduct!(Gradient::VARIANTS, STATES).map(|(&gradient, states)| {
        let (id, throughput) = (Id::new("ode-gradient", gradient.into(), Size::new(states.strict_cast::<u64>(), "states")), Throughput::Elements(states.strict_cast::<u64>()));
        let input = move || {
            let plant = &PLANTS[&(Stiffness::Stiff, states)];
            (must(thermal(&plant.network, &plant.rooms, sensed())), grid(HOUR, DAY), plant)
        };
        match gradient {
            Gradient::Forward => Case::new(
                id,
                throughput,
                input,
                |(model, grid, _)| ode::sensitivities(model, Method::Bdf, grid),
                |fixture, output| {
                    let (_, sensitivities) = output.as_ref().or_refuse("forward sensitivities solve")?;
                    differenced(fixture, |index| sensitivities.get(index).and_then(|lane| lane.iter().next_back().copied()))
                },
            ),
            Gradient::Adjoint => Case::new(
                id,
                throughput,
                input,
                |(model, grid, _)| ode::gradient(model, Method::Bdf, grid, None, |trajectory| vec![terminal(trajectory)]),
                |fixture, output| {
                    let (_, slopes) = output.as_ref().or_refuse("adjoint gradient solves")?;
                    differenced(fixture, |index| slopes.get((index, 0)).copied())
                },
            ),
        }
        .concurrent()
    });
    let sweeps = PARAMETER_SETS.into_iter().map(|sets| {
        Case::new(
            Id::new("ode-sweep", "parameters", Size::new(sets.strict_cast::<u64>(), "parameter-sets")),
            Throughput::Elements(sets.strict_cast::<u64>()),
            move || {
                let (plant, mut rng) = (&PLANTS[&(Stiffness::Stiff, STATES[0])], ChaCha8Rng::seed_from_u64(SEED));
                let nominal = parameters(&plant.network).map(|(_, value)| value).collect::<Vec<_>>();
                let design = DMatrix::from_fn(nominal.len(), sets, |row, _| nominal[row] * rng.random_range(0.8..1.2));
                (plant, grid(HOUR, DAY), design)
            },
            |(plant, grid, design)| ode::sweep(|| thermal(&plant.network, &plant.rooms, precise()), |scenario| ode::trajectory(scenario, Method::Bdf, grid), design.as_view()),
            |(plant, grid, design), outputs| {
                Refused::equal(outputs.len(), design.ncols(), "sweep answers every parameter set")?;
                iter::zip(outputs, design.column_iter())
                    .map(|(output, scenario)| {
                        let swept = output.as_ref().or_refuse("swept trajectory solves")?;
                        let mut sequential = thermal(&plant.network, &plant.rooms, precise()).or_refuse("sequential problem builds")?;
                        sequential.eqn.set_params(&FaerVec::from_slice(scenario.as_slice(), *sequential.context()));
                        let reference = ode::trajectory(&sequential, Method::Bdf, grid).or_refuse("sequential trajectory solves")?;
                        Refused::unless(swept.values.shape() == reference.values.shape(), "sweep keeps the sequential shape")?;
                        iter::zip(swept.values.iter(), reference.values.iter())
                            .try_for_each(|(&actual, &expected)| Refused::near(actual, expected, 1.0e-9, "sweep matches the sequential trajectory"))
                            .map(|()| digest(swept.values.iter().map(|value| value.to_le_bytes())))
                    })
                    .try_collect::<Vec<_>>()
                    .map(|digests| digest(digests.iter().map(|value| value.to_le_bytes())))
            },
        )
        .pooled()
    });
    let balances = STATES.into_iter().map(|states| {
        Case::new(
            Id::new("steady-state", "two-zone", Size::new(states.strict_cast::<u64>(), "states")),
            Throughput::Elements(states.strict_cast::<u64>()),
            move || (&PLANTS[&(Stiffness::Stiff, states)], Time::new::<second>(NOON)),
            |(plant, time)| steady(&plant.network, *time, outdoor, |instant, heats: &mut [Power]| plant.rooms.iter().for_each(|room| room.heat(instant.get::<second>(), heats))),
            |(plant, time), temperatures| {
                let Plant { rooms, network } = *plant;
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
    let exchanges = EXCHANGE_STEPS.into_iter().map(|steps| {
        Case::per_call(
            Id::new("cosimulation", "two-zone", Size::new(u64::from(steps), "steps")),
            Throughput::Elements(u64::from(steps)),
            move || Exchange::new(Wiring::Direct, HOUR, steps),
            Exchange::subsystems,
            Exchange::advanced,
            Exchange::staggered,
        )
    });
    let crossings = EXCHANGE_HOURS.into_iter().map(|hours| {
        Case::per_call(
            Id::new("master", "fmu-two-zone", Size::new(u64::from(hours), "hours")),
            Throughput::Elements(u64::from(hours * MINUTES)),
            move || Exchange::new(Wiring::Fmu, MINUTE, hours * MINUTES),
            Exchange::subsystems,
            Exchange::advanced,
            Exchange::staggered,
        )
    });
    let rates = STATES.into_iter().map(|states| {
        Case::stateful(
            Id::new("rhs", Stiffness::Stiff.into(), Size::new(states.strict_cast::<u64>(), "states")),
            Throughput::Elements(states.strict_cast::<u64>()),
            move || {
                let plant = &PLANTS[&(Stiffness::Stiff, states)];
                let stiff = must(thermal(&plant.network, &plant.rooms, precise()));
                let context = *stiff.context();
                let samples = (0..=WEEK)
                    .map(|hour| {
                        let time = f64::from(hour) * HOUR;
                        (time, FaerVec::from_vec(plant.rooms.iter().flat_map(|room| room.exact(time)).collect(), context), FaerVec::from_element(states - 1, 0.0, context))
                    })
                    .collect::<Vec<_>>();
                (stiff, samples, plant)
            },
            |(stiff, samples, _)| {
                let rhs = stiff.eqn.rhs();
                samples.iter_mut().for_each(|(time, state, rates)| rhs.call_inplace(state, *time, rates));
            },
            |(_, samples, plant), ()| {
                samples.iter().try_for_each(|(time, state, rates)| {
                    let (state, rates) = (state.inner().col_as_slice(0), rates.inner().col_as_slice(0));
                    Refused::equal(rates.len(), state.len(), "rates cover every free node")?;
                    iter::zip(rates, plant.rooms.iter().flat_map(|room| room.rates(*time, &state[room.node - 1..])))
                        .try_for_each(|(&actual, expected)| Refused::near(actual, expected, 1.0e-10, "rates match the node-by-node heat balance"))
                })?;
                Ok(digest(samples.iter().flat_map(|(_, _, rates)| rates.inner().col_as_slice(0).iter().map(|rate| rate.to_le_bytes()))))
            },
        )
        .allocating(Allocation::Zero)
        .concurrent()
    });
    trajectories.chain(gradients).chain(sweeps).chain(balances).chain(exchanges).chain(crossings).chain(rates)
}
