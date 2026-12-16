use core::f64::consts::PI;
use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use bounded_integer::BoundedU32;
use itertools::{Itertools as _, iproduct, izip};
use nalgebra::{DMatrix, DVector, Point3, Vector3};
use nlopt::Algorithm;
use nonempty_collections::{NEBTreeMap, nebtm};
use rasm_bench::{Case, Id, Refused, Size, digest, must};
use rasm_form_finding::relaxation::{Member, Response};
use rasm_form_finding::{Goal, Measure, Network, Node, densities, optima, relaxation};
use rasm_optimization::{Optimizer, Settings};
use rasm_stats::Bounds;
use strum::VariantArray;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, VariantArray)]
enum Course {
    Warp,
    Weft,
}

impl Course {
    const fn density(self) -> f64 {
        match self {
            Self::Warp => 2.2,
            Self::Weft => 3.1,
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NETS: [[u32; 2]; 2] = [[20, 25], [200, 250]];
const STIFFNESS: f64 = 10.0;
const REST: f64 = 0.75;
const PANEL: u32 = 5;
const LOAD: Vector3<f64> = Vector3::new(0.0, 0.0, -0.1);
const SETTLED: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-6);
const STARTS: [[f64; 2]; 4] = [[1.0, 1.0], [6.0, 1.5], [1.5, 6.0], [7.0, 7.0]];

// --- [MODELS] --------------------------------------------------------------------------

struct Relaxation {
    members: Vec<Member>,
    network: Network,
    points: Vec<(Point3<f64>, bool)>,
    loads: Vec<Vector3<f64>>,
}

struct Equilibrium {
    densities: DVector<f64>,
    network: Network,
}

struct Inverse {
    goals: Vec<Goal>,
    network: Network,
    space: NEBTreeMap<Course, Bounds>,
    groups: Vec<Course>,
    starts: DMatrix<f64>,
    targets: Vec<Point3<f64>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn node([width, _]: [u32; 2], x: u32, y: u32) -> usize { (y * width + x).strict_cast::<usize>() }

fn rim([width, height]: [u32; 2], x: u32, y: u32) -> bool { x == 0 || y == 0 || x == width - 1 || y == height - 1 }

fn courses(net @ [width, height]: [u32; 2]) -> Vec<([usize; 2], Course)> {
    iproduct!(0..height, 0..width - 1)
        .map(|(y, x)| ([node(net, x, y), node(net, x + 1, y)], Course::Warp))
        .chain(iproduct!(0..height - 1, 0..width).map(|(y, x)| ([node(net, x, y), node(net, x, y + 1)], Course::Weft)))
        .collect()
}

fn network(nodes: Vec<Node>, edges: Vec<[usize; 2]>) -> Network { must(Network::new(nodes, edges).map_err(Refused::joining("network refused"))) }

fn placed(anchored: bool, position: Point3<f64>, load: Vector3<f64>) -> Node {
    if anchored { Node::Support(position) } else { Node::Free { position: Point3::new(position.x, position.y, 0.0), load } }
}

fn load(node: &Node) -> Option<Vector3<f64>> {
    match *node {
        Node::Support(_) => None,
        Node::Free { load, .. } => Some(load),
    }
}

fn cable(from: Point3<f64>, to: Point3<f64>) -> Vector3<f64> {
    let span = to - from;
    STIFFNESS * (span.norm() - REST).max(0.0) * span.normalize()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        NETS,
        |[width, height]| Id::new("relaxation", "cable-net", Size::new(u64::from(width) * u64::from(height), "nodes")),
        |net @ [width, height]| {
            let panel = |coordinate: u32| (f64::from(coordinate), (PI * f64::from(coordinate % PANEL) / f64::from(PANEL)).sin(), coordinate.is_multiple_of(PANEL));
            let points = iproduct!((0..height - 1).map(panel).chain([(f64::from(height - 1), 0.0, true)]), (0..width - 1).map(panel).chain([(f64::from(width - 1), 0.0, true)]))
                .map(|((y, along, held), (x, across, fixed))| (Point3::new(x, y, -0.2 * across * along), held || fixed))
                .collect_vec();
            let edges = courses(net).into_iter().map(|(edge, _)| edge).collect_vec();
            let pulls = edges
                .iter()
                .flat_map(|&[first, second]| {
                    let pull = cable(points[first].0, points[second].0);
                    [(first, -pull), (second, pull)]
                })
                .into_grouping_map()
                .sum();
            let loads = (0..points.len()).map(|index| pulls[&index]).collect_vec();
            let nodes = iter::zip(&points, &loads).map(|(&(position, anchored), &load)| placed(anchored, position, load)).collect();
            Relaxation { members: vec![Member { stiffness: STIFFNESS, rest: REST, response: Response::Cable }; edges.len()], network: network(nodes, edges), points, loads }
        },
        |input| relaxation::equilibrium(&input.network, &input.members, SETTLED, const { NonZero::new(2_000).unwrap() }),
        |input, output| {
            let form = output.as_ref().map_err(Refused::joining("relaxation refused"))?;
            let edges = &input.network.edges;
            Refused::equal(form.positions.len(), input.points.len(), "node positions")?;
            Refused::equal(form.reactions.len(), input.points.len(), "node reactions")?;
            Refused::equal(form.forces.len(), edges.len(), "member forces")?;
            Refused::equal(form.lengths.len(), edges.len(), "member lengths")?;
            let nodes = izip!(&form.positions, &input.points, &input.loads, &form.reactions);
            nodes.clone().filter(|&(_, &(_, anchored), ..)| anchored).try_for_each(|(actual, (expected, _), pull, reaction)| {
                Refused::near((actual - expected).norm(), 0.0, 0.0, "node position against the prescribed equilibrium")?;
                Refused::near((reaction - pull).norm(), 0.0, 1.0e-4, "node reaction")
            })?;
            nodes.filter(|&(_, &(_, anchored), ..)| !anchored).try_for_each(|(actual, (expected, _), _, reaction)| {
                Refused::near((actual - expected).norm(), 0.0, 2.0e-5, "node position against the prescribed equilibrium")?;
                Refused::near(reaction.norm(), 0.0, SETTLED.get(), "node reaction")
            })?;
            izip!(edges, form.forces.iter(), form.lengths.iter()).try_for_each(|(&[first, second], &force, &length)| {
                let [start, end] = [input.points[first].0, input.points[second].0];
                Refused::near(force, cable(start, end).norm(), 1.0e-4, "member force")?;
                Refused::near(length, (end - start).norm(), 4.0e-5, "member length")
            })?;
            let resultant = input.network.nodes.iter().filter_map(load).sum::<Vector3<f64>>();
            Refused::near((form.reactions.iter().sum::<Vector3<f64>>() + resultant).norm(), 0.0, input.points.len() as f64 * SETTLED.get(), "global equilibrium")?;
            let sagged = form.positions.iter().filter(|point| point.z < 0.0).count();
            Refused::equal(sagged, input.points.iter().filter(|(_, anchored)| !anchored).count(), "free nodes sag and supports hold")?;
            Ok(digest([form.positions.len(), form.forces.len(), sagged].map(|length| length.strict_cast::<u64>().to_le_bytes())))
        },
    )
    .map(Case::pooled)
    .chain(
        Case::new(
            NETS,
            |[width, height]| Id::new("force-density", "cable-net", Size::new(u64::from(width) * u64::from(height), "nodes")),
            |net @ [width, height]| {
                let middle = [f64::from(width - 1) / 2.0, f64::from(height - 1) / 2.0];
                let nodes = iproduct!(0..height, 0..width)
                    .map(|(y, x)| {
                        let [across, along] = [f64::from(x), f64::from(y)];
                        placed(rim(net, x, y), Point3::new(across, along, 0.02 * (across - middle[0]) * (along - middle[1])), LOAD)
                    })
                    .collect();
                let edges = courses(net).into_iter().map(|(edge, _)| edge).collect_vec();
                Equilibrium { densities: DVector::from_element(edges.len(), 1.0), network: network(nodes, edges) }
            },
            |input| densities::equilibrium(&input.network, input.densities.as_view()),
            |input, output| {
                let balance = 1.0e-8;
                let form = output.as_ref().map_err(Refused::joining("force density refused"))?;
                let (nodes, edges) = (&input.network.nodes, &input.network.edges);
                Refused::equal(form.positions.len(), nodes.len(), "node positions")?;
                let pulls = izip!(edges, input.densities.iter())
                    .flat_map(|(&[first, second], &density)| {
                        let pull = (form.positions[second] - form.positions[first]) * density;
                        [(first, pull), (second, -pull)]
                    })
                    .into_grouping_map()
                    .sum();
                izip!(0.., nodes, &form.reactions).filter_map(|(index, node, reaction)| Some((index, load(node)?, reaction))).try_for_each(|(index, applied, reaction)| {
                    Refused::near((applied + pulls.get(&index).copied().unwrap_or_else(Vector3::zeros)).norm(), 0.0, balance, "free node balance of load and member pulls")?;
                    Refused::near(reaction.norm(), 0.0, balance, "free node reaction")
                })?;
                izip!(edges, input.densities.iter(), form.forces.iter(), form.lengths.iter()).try_for_each(|(&[first, second], &density, &force, &length)| {
                    Refused::near(length, (form.positions[second] - form.positions[first]).norm(), balance, "member length")?;
                    Refused::near(force, density * length, balance, "member force as density times length")
                })?;
                let loads = nodes.iter().filter_map(load).sum::<Vector3<f64>>();
                Refused::near((form.reactions.iter().sum::<Vector3<f64>>() + loads).norm(), 0.0, balance * nodes.len() as f64, "global equilibrium")?;
                Ok(digest([form.positions.len(), form.forces.len()].map(|length| length.strict_cast::<u64>().to_le_bytes())))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            [[10_u32, 10], [100, 100]],
            |[width, height]| Id::new("inverse-form", "multistart", Size::new(u64::from(width) * u64::from(height), "nodes")),
            |net @ [width, height]| {
                let nodes = iproduct!(0..height, 0..width).map(|(y, x)| placed(rim(net, x, y), Point3::new(f64::from(x), f64::from(y), 0.0), LOAD)).collect_vec();
                let (edges, groups): (Vec<_>, Vec<_>) = courses(net).into_iter().unzip();
                let free = nodes.iter().positions(|node| matches!(node, Node::Free { .. })).collect_vec();
                let truth = DVector::from_iterator(groups.len(), groups.iter().map(|course| course.density()));
                let network = network(nodes, edges);
                let targets = must(densities::equilibrium(&network, truth.as_view()).map_err(Refused::joining("target form refused"))).positions;
                let bounds = must(Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 }));
                Inverse {
                    goals: free.into_iter().map(|index| Goal { weight: 1.0, measure: Measure::Position { node: index, target: targets[index] } }).collect(),
                    network,
                    space: nebtm! { Course::Warp => bounds, Course::Weft => bounds },
                    groups,
                    starts: DMatrix::from_fn(Course::VARIANTS.len(), STARTS.len(), |row, column| STARTS[column][row]),
                    targets,
                }
            },
            |input| {
                optima(
                    &input.network,
                    &input.goals,
                    &input.space,
                    &input.groups,
                    input.starts.as_view(),
                    &const {
                        Settings {
                            optimizer: Optimizer {
                                algorithm: Algorithm::Lbfgs,
                                maxeval: BoundedU32::const_new::<400>(),
                                ftol_abs: Some(as_const!(StrictlyPositiveFinite, 1.0e-14)),
                                xtol_rel: Some(as_const!(StrictlyPositiveFinite, 1.0e-12)),
                                ..
                            },
                            seed: 7,
                            ..
                        }
                    },
                )
            },
            |input, output| {
                let found = output.as_ref().map_err(Refused::joining("inverse form finding refused"))?;
                Refused::equal(found.len(), input.starts.ncols(), "one optimum per start")?;
                let optima = found.iter().map(Result::as_ref).collect::<Result<Vec<_>, _>>().map_err(Refused::joining("start refused"))?;
                optima
                    .iter()
                    .flat_map(|optimum| iter::zip(optimum.solution.point.iter(), Course::VARIANTS))
                    .try_for_each(|(&density, course)| Refused::near(density, course.density(), 1.0e-5, "recovered course density"))?;
                optima.iter().try_for_each(|optimum| Refused::near(optimum.solution.objective, 0.0, 1.0e-10, "residual objective"))?;
                optima
                    .iter()
                    .flat_map(|optimum| iter::zip(&optimum.form.positions, &input.targets))
                    .try_for_each(|(actual, target)| Refused::near((actual - target).norm(), 0.0, 1.0e-6, "node against its target shape"))?;
                Ok(digest([found.len().strict_cast::<u64>().to_le_bytes()]))
            },
        )
        .map(Case::pooled),
    )
}
