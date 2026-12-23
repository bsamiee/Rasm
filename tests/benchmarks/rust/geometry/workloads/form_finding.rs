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
use rasm_form_finding::inverse::{Goal, Measure, optima};
use rasm_form_finding::relaxation::{Member, Response};
use rasm_form_finding::{Network, Node, densities, relaxation};
use rasm_optimization::nonlinear::{Optimizer, Settings};
use rasm_stats::Bounds;
use strum::VariantArray;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [VALUES] --------------------------------------------------------------------------

const CABLE: Member = Member { stiffness: 10.0, rest: 0.75, response: Response::Cable };
const NETS: [[u32; 2]; 2] = [[20, 25], [200, 250]];
const PANEL: u32 = 5;

const SETTLED: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-6);
const STARTS: [[f64; 2]; 4] = [[1.0, 1.0], [6.0, 1.5], [1.5, 6.0], [7.0, 7.0]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Relaxation {
    members: Vec<Member>,
    network: Network,
    expected: Vec<(Point3<f64>, Option<Vector3<f64>>)>,
}

struct Equilibrium {
    densities: DVector<f64>,
    network: Network,
}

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

struct Inverse {
    goals: Vec<Goal>,
    network: Network,
    space: NEBTreeMap<Course, Bounds>,
    groups: Vec<Course>,
    starts: DMatrix<f64>,
    targets: Vec<Point3<f64>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn load(node: &Node) -> Option<Vector3<f64>> {
    match *node {
        Node::Support(_) => None,
        Node::Free { load, .. } => Some(load),
    }
}

fn nodal_pulls(nodes: usize, members: impl IntoIterator<Item = ([usize; 2], Vector3<f64>)>) -> Vec<Vector3<f64>> {
    let mut loads = vec![Vector3::zeros(); nodes];
    members.into_iter().for_each(|([first, second], pull)| {
        loads[first] += pull;
        loads[second] -= pull;
    });
    loads
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn network(nodes: Vec<Node>, edges: Vec<[usize; 2]>) -> Network { must(Network::new(nodes, edges).map_err(Refused::joining("network refused"))) }

fn courses([width, height]: [u32; 2]) -> impl Iterator<Item = ([usize; 2], Course)> {
    let node = move |x: u32, y: u32| (y * width + x).strict_cast::<usize>();
    iproduct!(0..height, 0..width - 1)
        .map(move |(y, x)| ([node(x, y), node(x + 1, y)], Course::Warp))
        .chain(iproduct!(0..height - 1, 0..width).map(move |(y, x)| ([node(x, y), node(x, y + 1)], Course::Weft)))
}

fn perimeter_supports([width, height]: [u32; 2], elevation: impl Fn(f64, f64) -> f64) -> Vec<Node> {
    iproduct!(0..height, 0..width)
        .map(|(y, x)| {
            let [across, along] = [x, y].map(f64::from);
            let rim = x == 0 || y == 0 || x == width - 1 || y == height - 1;
            placed([across, along], rim.then(|| elevation(across, along)), Vector3::new(0.0, 0.0, -0.1))
        })
        .collect()
}

fn placed([x, y]: [f64; 2], elevation: Option<f64>, load: Vector3<f64>) -> Node {
    match elevation {
        Some(z) => Node::Support(Point3::new(x, y, z)),
        None => Node::Free { position: Point3::new(x, y, 0.0), load },
    }
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        NETS,
        |[width, height]| Id::new("relaxation", "cable-net", Size::new(u64::from(width) * u64::from(height), "nodes")),
        |net @ [width, height]| {
            let axis = |length: u32| {
                (0..length - 1).map(|coordinate| (f64::from(coordinate), (PI * f64::from(coordinate % PANEL) / f64::from(PANEL)).sin(), coordinate.is_multiple_of(PANEL))).chain([(
                    f64::from(length - 1),
                    0.0,
                    true,
                )])
            };
            let points = iproduct!(axis(height), axis(width)).map(|((y, along, held), (x, across, fixed))| (Point3::new(x, y, -0.2 * across * along), held || fixed)).collect_vec();
            let edges = courses(net).map(|(edge, _)| edge).collect_vec();
            let loads = nodal_pulls(
                points.len(),
                edges.iter().copied().map(|edge @ [first, second]| {
                    let span = points[second].0 - points[first].0;
                    let length = span.norm();
                    let pull = CABLE.stiffness * (length - CABLE.rest).max(0.0) * span.unscale(length);
                    (edge, -pull)
                }),
            );
            let (nodes, expected) =
                iter::zip(points, loads).map(|((position, anchored), load)| (placed([position.x, position.y], anchored.then_some(position.z), load), (position, anchored.then_some(load)))).unzip();
            Relaxation { members: vec![CABLE; edges.len()], network: network(nodes, edges), expected }
        },
        |input| relaxation::equilibrium(&input.network, &input.members, SETTLED, const { NonZero::new(2_000).unwrap() }),
        |input, output| {
            let form = output.as_ref().map_err(Refused::joining("relaxation refused"))?;
            let edges = &input.network.edges;
            Refused::equal(form.positions.len(), input.expected.len(), "node positions")?;
            Refused::equal(form.reactions.len(), input.expected.len(), "node reactions")?;
            Refused::equal(form.forces.len(), edges.len(), "member forces")?;
            Refused::equal(form.lengths.len(), edges.len(), "member lengths")?;
            izip!(&form.positions, &input.expected, &form.reactions).try_for_each(|(actual, (expected, anchor), reaction)| {
                let (position_tolerance, expected_reaction, reaction_tolerance) = match *anchor {
                    Some(pull) => (0.0, pull, 1.0e-4),
                    None => (2.0e-5, Vector3::zeros(), SETTLED.get()),
                };
                Refused::near((actual - expected).norm(), 0.0, position_tolerance, "node position against the prescribed equilibrium")?;
                Refused::near((reaction - expected_reaction).norm(), 0.0, reaction_tolerance, "node reaction")
            })?;
            izip!(edges, form.forces.iter(), form.lengths.iter()).try_for_each(|(&[first, second], &force, &length)| {
                let span = (input.expected[second].0 - input.expected[first].0).norm();
                Refused::near(force, CABLE.stiffness * (span - CABLE.rest).max(0.0), 1.0e-4, "member force")?;
                Refused::near(length, span, 4.0e-5, "member length")
            })?;
            let resultant = input.network.nodes.iter().filter_map(load).sum::<Vector3<f64>>();
            Refused::near((form.reactions.iter().sum::<Vector3<f64>>() + resultant).norm(), 0.0, input.expected.len() as f64 * SETTLED.get(), "global equilibrium")?;
            let sagged = form.positions.iter().filter(|point| point.z < 0.0).count();
            Refused::equal(sagged, input.expected.iter().filter(|(_, anchor)| anchor.is_none()).count(), "free nodes sag and supports hold")?;
            Ok(digest([form.positions.len(), form.forces.len(), sagged].map(|length| length.strict_cast::<u64>().to_le_bytes())))
        },
    )
    .chain(Case::new(
        NETS,
        |[width, height]| Id::new("force-density", "cable-net", Size::new(u64::from(width) * u64::from(height), "nodes")),
        |net @ [width, height]| {
            let [across, along] = [width - 1, height - 1].map(|span| f64::from(span) / 2.0);
            let nodes = perimeter_supports(net, |x, y| 0.02 * (x - across) * (y - along));
            let edges = courses(net).map(|(edge, _)| edge).collect_vec();
            Equilibrium { densities: DVector::from_element(edges.len(), 1.0), network: network(nodes, edges) }
        },
        |input| densities::equilibrium(&input.network, input.densities.as_view()),
        |input, output| {
            let balance = 1.0e-8;
            let form = output.as_ref().map_err(Refused::joining("force density refused"))?;
            let (nodes, edges) = (&input.network.nodes, &input.network.edges);
            Refused::equal(form.positions.len(), nodes.len(), "node positions")?;
            let pulls = nodal_pulls(
                nodes.len(),
                iter::zip(edges.iter().copied(), input.densities.iter()).map(|(edge @ [first, second], &density)| (edge, (form.positions[second] - form.positions[first]) * density)),
            );
            izip!(0.., nodes, &form.reactions).filter_map(|(index, node, reaction)| Some((index, load(node)?, reaction))).try_for_each(|(index, applied, reaction)| {
                Refused::near((applied + pulls[index]).norm(), 0.0, balance, "free node balance of load and member pulls")?;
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
    ))
    .chain(Case::new(
        [[10_u32, 10], [100, 100]],
        |[width, height]| Id::new("inverse-form", "multistart", Size::new(u64::from(width) * u64::from(height), "nodes")),
        |net| {
            let (edges, groups): (Vec<_>, Vec<_>) = courses(net).unzip();
            let truth = DVector::from_iterator(groups.len(), groups.iter().map(|course| course.density()));
            let network = network(perimeter_supports(net, |_, _| 0.0), edges);
            let targets = {
                let mut workspace = must(densities::Workspace::new(&network));
                must(workspace.positions(truth.as_view()).map_err(Refused::joining("target form refused"))).to_vec()
            };
            let bounds = must(Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 }));
            Inverse {
                goals: network
                    .nodes
                    .iter()
                    .positions(|node| matches!(node, Node::Free { .. }))
                    .map(|index| Goal { weight: 1.0, measure: Measure::Position { node: index, target: targets[index] } })
                    .collect(),
                network,
                space: nebtm! { Course::Warp => bounds, Course::Weft => bounds },
                groups,
                starts: DMatrix::from_column_slice(Course::VARIANTS.len(), STARTS.len(), STARTS.as_flattened()),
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
            found.iter().try_for_each(|optimum| {
                let optimum = optimum.as_ref().map_err(Refused::joining("start refused"))?;
                iter::zip(optimum.solution.point.iter(), Course::VARIANTS).try_for_each(|(&density, course)| Refused::near(density, course.density(), 1.0e-5, "recovered course density"))?;
                Refused::near(optimum.solution.objective, 0.0, 1.0e-10, "residual objective")?;
                iter::zip(&optimum.form.positions, &input.targets).try_for_each(|(actual, target)| Refused::near((actual - target).norm(), 0.0, 1.0e-6, "node against its target shape"))
            })?;
            Ok(digest([found.len().strict_cast::<u64>().to_le_bytes()]))
        },
    ))
    .map(Case::pooled)
}
