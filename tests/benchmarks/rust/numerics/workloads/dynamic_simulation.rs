use core::f64::consts::TAU;
use core::iter;
use core::sync::atomic::AtomicBool;
use std::sync::LazyLock;

use diffsol::{FaerContext, FaerSparseMat, FaerVec, NonLinearOp as _, OdeEquations as _, OdeEquationsImplicit, OdeSolverProblem, Vector as _, VectorCommon as _};
use nalgebra::DMatrix;
use nonempty_collections::NEVec;
use petgraph::data::{Element, FromElements as _};
use petgraph::graph::UnGraph;
use rasm_bench::{digest_chunks, must};
use rasm_dynamic_simulation::ode::{self, Method};
use rasm_dynamic_simulation::{Connection, Endpoint, Grid, Network, Node, Options, Stop, Trajectory, instance, master, problem};
use uom::si::f64::{HeatCapacity, Power, TemperatureInterval, ThermalConductance, ThermodynamicTemperature, Time};
use uom::si::heat_capacity::joule_per_kelvin;
use uom::si::power::watt;
use uom::si::temperature_interval;
use uom::si::thermal_conductance::watt_per_kelvin;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;

use super::{Case, Failure, must_many};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Regime {
    Nonstiff,
    Stiff,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOUR: f64 = 3600.0;
const YEAR: u32 = 8760;
const PAIRS: u16 = 8;
const DAILY: f64 = TAU / (24.0 * HOUR);
const ANNUAL: f64 = TAU / (8760.0 * HOUR);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct ThermalPair {
    capacity: f64,
    exterior: f64,
    interior: f64,
    mean: f64,
    difference: f64,
    gain: f64,
}

impl ThermalPair {
    fn new(regime: Regime, index: u16) -> Self {
        let index = f64::from(index);
        let exterior = 10.0_f64.mul_add(index, 80.0);
        Self {
            capacity: exterior * HOUR * 3.0_f64.mul_add(index, 8.0),
            exterior,
            interior: exterior
                * match regime {
                    Regime::Nonstiff => 0.8,
                    Regime::Stiff => 160.0,
                },
            mean: 0.1_f64.mul_add(index, 302.0),
            difference: 0.25_f64.mul_add(index, 3.0),
            gain: 20.0_f64.mul_add(index, 200.0),
        }
    }

    const fn initial(self) -> [f64; 2] { [self.mean + self.difference, self.mean - self.difference] }

    fn gains(self, time: f64) -> [f64; 2] {
        let difference = 150.0_f64.mul_add((DAILY * time).sin(), 100.0);
        [self.gain + difference, self.gain - difference]
    }

    fn exact(self, time: f64) -> [f64; 2] {
        let exchange = 2.0_f64.mul_add(self.interior, self.exterior);
        let mean = mode(self.exterior / self.capacity, self.mean, 290.0 + self.gain / self.exterior, &[(DAILY, 8.0), (ANNUAL, 11.0)], time);
        let difference = mode(exchange / self.capacity, self.difference, 100.0 / exchange, &[(DAILY, 150.0 / exchange)], time);
        [mean + difference, mean - difference]
    }

    fn rates(self, time: f64, states: &[f64]) -> [f64; 2] {
        let ambient = ambient(time);
        let [first_gain, second_gain] = self.gains(time);
        let balance = |temperature, other, gain| self.exterior.mul_add(ambient - temperature, self.interior.mul_add(other - temperature, gain)) / self.capacity;
        [balance(states[0], states[1], first_gain), balance(states[1], states[0], second_gain)]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn pairs(regime: Regime) -> impl Iterator<Item = ThermalPair> { (0..PAIRS).map(move |index| ThermalPair::new(regime, index)) }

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

fn network(nodes: impl IntoIterator<Item = Node>, edges: impl IntoIterator<Item = (usize, usize, f64)>) -> Network {
    must_many(Network::new(UnGraph::from_elements(nodes.into_iter().map(|weight| Element::Node { weight }).chain(edges.into_iter().map(|(source, target, conductance)| Element::Edge {
        source,
        target,
        weight: ThermalConductance::new::<watt_per_kelvin>(conductance),
    })))))
}

fn capacity(value: f64) -> Node { Node::Capacity(HeatCapacity::new::<joule_per_kelvin>(value)) }

fn thermal_network(regime: Regime) -> Network {
    network(
        iter::once(Node::Boundary).chain(pairs(regime).flat_map(|pair| [capacity(pair.capacity); 2])),
        pairs(regime).enumerate().flat_map(|(index, pair)| {
            let first = index * 2 + 1;
            [(0, first, pair.exterior), (0, first + 1, pair.exterior), (first, first + 1, pair.interior)]
        }),
    )
}

fn grid(hours: u32) -> Grid { must(Grid::try_new(must(NEVec::try_from_vec((0..=hours).map(|hour| Time::new::<second>(f64::from(hour) * HOUR)).collect()).ok_or("missing simulation instants")))) }

fn precise() -> Options { Options { rtol: Some(2.0e-9), atol: Some(TemperatureInterval::new::<temperature_interval::kelvin>(1.0e-7)), ..Options::default() } }

fn annual_problem(regime: Regime) -> OdeSolverProblem<impl OdeEquationsImplicit<M = FaerSparseMat<f64>, V = FaerVec<f64>, T = f64, C = FaerContext>> {
    static NONSTIFF: LazyLock<Network> = LazyLock::new(|| thermal_network(Regime::Nonstiff));
    static STIFF: LazyLock<Network> = LazyLock::new(|| thermal_network(Regime::Stiff));
    let network = match regime {
        Regime::Nonstiff => &*NONSTIFF,
        Regime::Stiff => &*STIFF,
    };
    let models = pairs(regime).collect::<Vec<_>>();
    let initial = iter::once(ambient(0.0)).chain(models.iter().copied().flat_map(ThermalPair::initial)).map(ThermodynamicTemperature::new::<kelvin>).collect::<Vec<_>>();
    let mut configured = must(problem(
        network,
        &initial,
        Time::new::<second>(0.0),
        |time, temperatures| temperatures[0] = ThermodynamicTemperature::new::<kelvin>(ambient(time.get::<second>())),
        move |time, heats| {
            let time = time.get::<second>();
            for (&pair, gains) in iter::zip(&models, heats[1..].as_chunks_mut::<2>().0) {
                gains.copy_from_slice(&pair.gains(time).map(Power::new::<watt>));
            }
        },
        precise(),
    ));
    configured.ode_options.max_number_timesteps = must(usize::try_from(YEAR)) * 64;
    configured
}

fn cosimulation(hours: u32) -> Case {
    const COSIM_CONDUCTANCE: f64 = 120.0;
    const COSIM_TAU: [f64; 2] = [8.0 * HOUR, 20.0 * HOUR];
    const COSIM_INITIAL: [f64; 2] = [300.0, 330.0];
    let networks = COSIM_TAU.map(|time| network([Node::Boundary, capacity(COSIM_CONDUCTANCE * time)], [(0, 1, COSIM_CONDUCTANCE)]));
    let probes = [0, 1].map(|subsystem| Endpoint { subsystem, reference: 1 });
    let links = [0, 1].map(|source| Connection { source: probes[source], target: Endpoint { subsystem: 1 - source, reference: 0 } });
    Case::new(
        format!("master/two-zone-cycle/{hours}-hours"),
        u64::from(hours),
        (networks, grid(hours)),
        move |(networks, grid)| {
            let subsystems = networks
                .iter()
                .enumerate()
                .map(|(index, network)| {
                    let initial = [COSIM_INITIAL[1 - index], COSIM_INITIAL[index]].into_iter().map(ThermodynamicTemperature::new::<kelvin>).collect();
                    instance(network.clone(), initial, Method::Bdf, precise()).map(master::Subsystem::from)
                })
                .collect::<Result<Vec<_>, _>>()?;
            master::trajectory(subsystems, &links, grid, &probes, &AtomicBool::new(false)).map_err(Failure::DynamicsMany)
        },
        move |(_, grid), (trajectory, late): &(Trajectory, Vec<Connection>)| {
            let values: &DMatrix<f64> = trajectory.as_ref();
            let times: &[Time] = trajectory.as_ref();
            let stop: &Option<Stop> = trajectory.as_ref();
            assert!(late.len() == 1 && links.contains(&late[0]), "cyclic thermal master must tear exactly one connection");
            assert!(stop.is_none() && times == grid.as_ref(), "cyclic thermal master did not reach all communication instants");
            assert!(values.shape() == (2, times.len()), "cyclic thermal master returned the wrong state shape");
            let delayed = late[0].source.subsystem;
            let first = 1 - delayed;
            let decay = COSIM_TAU.map(|time| (-HOUR / time).exp());
            let exact = iter::successors(Some(COSIM_INITIAL), |previous| {
                let earlier = decay[first].mul_add(previous[first] - previous[delayed], previous[delayed]);
                let later = decay[delayed].mul_add(previous[delayed] - earlier, earlier);
                Some(if first == 0 { [earlier, later] } else { [later, earlier] })
            });
            assert!(values.iter().zip(exact.flatten()).all(|(&actual, expected)| (actual - expected).abs() < 2.0e-3), "thermal master disagrees with the analytical staggered RC exchange");
            Ok(digest_chunks(values.iter().copied().map(f64::to_le_bytes)))
        },
    )
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    fn annual_trajectory(regime: Regime) -> Case {
        let (method, name) = match regime {
            Regime::Nonstiff => (Method::Tsit45, "nonstiff-tsit45"),
            Regime::Stiff => (Method::Bdf, "stiff-bdf"),
        };
        let grid = grid(YEAR);
        let expected = grid
            .iter()
            .flat_map(|time| {
                let time = time.get::<second>();
                iter::once(ambient(time)).chain(pairs(regime).flat_map(move |pair| pair.exact(time)))
            })
            .collect::<Vec<_>>();
        Case::new(
            format!("ode/annual/{name}/{YEAR}-hours"),
            u64::from(YEAR),
            (annual_problem(regime), grid, expected),
            move |(problem, grid, _)| ode::trajectory(problem, method, grid).map_err(Failure::Dynamics),
            |(_, grid, expected), trajectory| {
                let values: &DMatrix<f64> = trajectory.as_ref();
                let times: &[Time] = trajectory.as_ref();
                let stop: &Option<Stop> = trajectory.as_ref();
                assert!(stop.is_none() && times == grid.as_ref(), "annual ODE did not reach the complete hourly grid");
                assert!(values.shape() == (usize::from(PAIRS) * 2 + 1, times.len()), "annual ODE returned the wrong state shape");
                assert!(values.iter().zip(expected).all(|(&actual, &exact)| (actual - exact).abs() < 2.0e-3), "annual ODE disagrees with the analytical thermal modes");
                Ok(digest_chunks(values.iter().copied().map(f64::to_le_bytes)))
            },
        )
    }
    fn rhs_samples(hours: u32) -> Case {
        let regime = Regime::Stiff;
        let problem = annual_problem(regime);
        let context = *problem.context();
        let samples = (0..=hours)
            .map(|hour| {
                let time = f64::from(hour) * HOUR;
                let input = FaerVec::from_vec(pairs(regime).flat_map(|pair| pair.exact(time)).collect(), context);
                let output = FaerVec::from_element(usize::from(PAIRS) * 2, 0.0, context);
                (time, input, output)
            })
            .collect::<Vec<_>>();
        Case::new(
            format!("lumped-rhs/stiff/{hours}-hours"),
            u64::from(hours) + 1,
            (problem, samples),
            |(problem, samples)| {
                let rhs = problem.eqn.rhs();
                for (time, input, output) in samples {
                    rhs.call_inplace(input, *time, output);
                }
                Ok(())
            },
            move |(_, samples), ()| {
                assert!(
                    samples.iter().all(|(time, input, output)| {
                        let exact = pairs(regime).zip(input.inner().col_as_slice(0).as_chunks::<2>().0).flat_map(|(pair, states)| pair.rates(*time, states));
                        iter::zip(output.inner().col_as_slice(0), exact).all(|(&actual, expected)| (actual - expected).abs() < 1.0e-10)
                    }),
                    "lumped RHS disagrees with an independent node-by-node heat balance"
                );
                Ok(digest_chunks(samples.iter().flat_map(|(_, _, output)| output.inner().col_as_slice(0).iter().copied()).map(f64::to_le_bytes)))
            },
        )
        .zero_alloc()
    }
    [Regime::Nonstiff, Regime::Stiff].into_iter().map(annual_trajectory).chain([168, YEAR].into_iter().map(rhs_samples)).chain([24, 168].into_iter().map(cosimulation))
}
