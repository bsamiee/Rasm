use core::iter;
use core::num::NonZero;
use core::ops::RangeFull;

use itertools::{Itertools as _, iproduct};
use nalgebra::{Isometry3, Point3, Rotation3, Unit, Vector3};
use nonempty_collections::NESlice;
use parry3d_f64::partitioning::{Bvh, BvhBuildStrategy};
use parry3d_f64::shape::SharedShape;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Allocation, Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_proximity::rays::{self, Hit};
use rasm_proximity::{Assembly, Cloud, Icp, Interference, Metric, Neighborhood, Projection, Target, clashes, containing, nearest, normals, project, register};
use rasm_stats::OpenUnitInterval;
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Strategy {
    Binned,
    Ploc,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Order {
    Coherent,
    Shuffled,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Clustering {
    Sparse,
    Dense,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Query {
    Knn,
    Normals,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Fit {
    Point,
    Plane,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIDES: [u32; 2] = [12, 128];
const RAYS: [u32; 2] = [1_000, 100_000];
const PROBES: [u32; 2] = [1_000, 100_000];
const SIDE: u32 = 128;
const SPACING: f64 = 3.0;
const SHUFFLE: u32 = 65_537;
const MOVED: u32 = 8;
const LIFT: f64 = 0.5;
const DEPTH: f64 = 0.25;
const JITTER: f64 = 0.1;
const NEIGHBORS: NonZero<usize> = NonZero::new(8).unwrap();
const SEED: u64 = 42;

// --- [MODELS] --------------------------------------------------------------------------

struct Hierarchy {
    strategy: BvhBuildStrategy,
    elements: Vec<(Isometry3<f64>, SharedShape)>,
    side: u32,
}

#[derive(Clone)]
struct Refit {
    assembly: Assembly,
    moves: Vec<(usize, Option<(Isometry3<f64>, SharedShape)>)>,
    side: u32,
}

struct Casting {
    assembly: Assembly,
    rays: Vec<(Point3<f64>, Unit<Vector3<f64>>, RangeFull)>,
    expected: Vec<Option<u32>>,
}

struct Clusters {
    assembly: Assembly,
    pairs: Vec<(usize, usize)>,
}

struct Probes {
    assembly: Assembly,
    points: Vec<Point3<f64>>,
    expected: Vec<(usize, Point3<f64>, f64)>,
}

struct Neighbors {
    cloud: Cloud,
    queries: Vec<Point3<f64>>,
    offsets: Vec<f64>,
}

struct Orientation {
    cloud: Cloud,
    points: Vec<Point3<f64>>,
    viewpoint: Point3<f64>,
    normal: Unit<Vector3<f64>>,
}

struct Alignment {
    cloud: Cloud,
    source: Vec<Point3<f64>>,
    truth: Isometry3<f64>,
    icp: Icp,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn center(index: u32, side: u32) -> Point3<f64> { Point3::new(f64::from(index % side) * SPACING, f64::from(index / side) * SPACING, 0.0) }

fn placement(point: Point3<f64>) -> Isometry3<f64> { Isometry3::translation(point.x, point.y, point.z) }

fn boxes(placements: impl Iterator<Item = Isometry3<f64>>) -> Vec<(Isometry3<f64>, SharedShape)> {
    let shape = SharedShape::cuboid(1.0, 1.0, 1.0);
    placements.map(|placed| (placed, shape.clone())).collect()
}

fn grid(side: u32) -> Vec<(Isometry3<f64>, SharedShape)> { boxes((0..side.pow(2)).map(|index| placement(center(index, side)))) }

fn assembly(elements: &[(Isometry3<f64>, SharedShape)]) -> Assembly {
    must(Assembly::new(BvhBuildStrategy::Binned, elements.iter().cloned()).map_err(|errors| Refused::joined("assembly refused", errors)))
}

fn ray_batch(count: u32, stride: u32) -> Casting {
    let (rays, expected) = (0..count)
        .map(|index| (u64::from(index) * u64::from(stride) % u64::from(count)).strict_cast::<u32>())
        .map(|index| {
            let element = index % SIDE.pow(2);
            let miss = index.is_multiple_of(5);
            let origin = center(element, SIDE) + Vector3::new(if miss { 1.5 } else { 0.1 }, 0.1, 10.0);
            ((origin, -Vector3::z_axis(), ..), (!miss).then_some(element))
        })
        .unzip();
    Casting { assembly: assembly(&grid(SIDE)), rays, expected }
}

fn probes(count: u32) -> Probes {
    let mut rng = ChaCha8Rng::seed_from_u64(SEED);
    let (points, expected) = (0..count)
        .map(|index| {
            let element = (u64::from(index) * u64::from(SHUFFLE) % u64::from(SIDE.pow(2))).strict_cast::<u32>();
            let surface = center(element, SIDE) + Vector3::new(rng.random_range(-0.5..0.5), rng.random_range(-0.5..0.5), 1.0);
            let depth = if index.is_multiple_of(2) { DEPTH } else { -DEPTH };
            (surface + Vector3::z() * depth, (element.strict_cast::<usize>(), surface, depth))
        })
        .unzip();
    Probes { assembly: assembly(&grid(SIDE)), points, expected }
}

fn answered<T>(rays: u32) -> Allocation {
    Allocation::Bounded {
        blocks: 3 + rays.next_power_of_two().ilog2().strict_cast::<usize>(),
        bytes: rays.strict_cast::<usize>() * (size_of::<T>() + size_of::<bool>()) + size_of::<[[usize; 3]; 63]>() + size_of::<usize>(),
    }
}

fn scan([columns, rows]: [u32; 2]) -> (Vec<Point3<f64>>, Rotation3<f64>, ChaCha8Rng) {
    let tilt = Rotation3::from_euler_angles(0.3, -0.2, 0.5);
    let mut rng = ChaCha8Rng::seed_from_u64(SEED);
    let points = iproduct!(0..rows, 0..columns)
        .map(|(row, column)| tilt * Point3::new(f64::from(column) + rng.random_range(-JITTER..JITTER), f64::from(row) + rng.random_range(-JITTER..JITTER), 0.0))
        .collect();
    (points, tilt, rng)
}

fn cloud(points: &[Point3<f64>]) -> Cloud { must(Cloud::new(&must(NESlice::try_from_slice(points).ok_or("empty point cloud")))) }

fn checked_projection(found: &Projection, &(element, surface, depth): &(usize, Point3<f64>, f64)) -> Result<(), Refused> {
    Refused::equal(found.element, element, "element nearest a probe")?;
    Refused::near((found.point - surface).norm(), 0.0, 1.0e-12, "projected point on the element top")?;
    Refused::near(found.distance, depth, 1.0e-12, "signed distance to the element top")
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let builds = iproduct!(Strategy::VARIANTS, SIDES).map(|(&strategy, side)| {
        let count = u64::from(side).pow(2);
        Case::new(
            Id::new("bvh-build", strategy.into(), Size::new(count, "boxes")),
            Throughput::Elements(count),
            move || Hierarchy {
                strategy: match strategy {
                    Strategy::Binned => BvhBuildStrategy::Binned,
                    Strategy::Ploc => BvhBuildStrategy::Ploc,
                },
                elements: grid(side),
                side,
            },
            |input| Assembly::new(input.strategy, input.elements.iter().cloned()),
            |input, output| {
                let bvh: &Bvh = output.as_ref().map_err(|errors| Refused::joined("assembly refused", errors))?.as_ref();

                let farthest = f64::from(input.side - 1).mul_add(SPACING, 1.0);
                let bounds = bvh.root_aabb();
                Refused::equal(bvh.leaf_count(), input.side.pow(2), "indexed leaf count")?;
                Refused::near((Point3::from(bounds.mins) - Point3::new(-1.0, -1.0, -1.0)).norm(), 0.0, 1.0e-12, "root lower corner")?;
                Refused::near((Point3::from(bounds.maxs) - Point3::new(farthest, farthest, 1.0)).norm(), 0.0, 1.0e-12, "root upper corner")?;
                let leaves = bvh.leaves(|_| true).sorted_unstable().collect_vec();
                Refused::unless(leaves.iter().copied().eq(0..input.side.pow(2)), "leaf ids differ from the element indices")?;
                leaves.iter().try_for_each(|&leaf| {
                    let aabb = bvh.leaf_node(leaf).or_refuse("leaf without a node")?.aabb();
                    let middle = center(leaf, input.side);
                    Refused::near((Point3::from(aabb.mins) - middle + Vector3::repeat(1.0)).norm(), 0.0, 1.0e-12, "leaf lower corner")?;
                    Refused::near((Point3::from(aabb.maxs) - middle - Vector3::repeat(1.0)).norm(), 0.0, 1.0e-12, "leaf upper corner")
                })?;
                Ok(digest(leaves.iter().map(|&leaf| u64::from(leaf).to_le_bytes())))
            },
        )
        .pooled()
    });
    let refits = SIDES.into_iter().map(|side| {
        let count = u64::from(side).pow(2);
        Case::mutating(
            Id::new("bvh-refit", "moved-subset", Size::new(count, "boxes")),
            Throughput::Elements(count),
            move || {
                let shape = SharedShape::cuboid(1.0, 1.0, 1.0);
                let moves = (0..side.pow(2))
                    .step_by(MOVED.strict_cast::<usize>())
                    .map(|index| (index.strict_cast::<usize>(), Some((placement(center(index, side) + Vector3::z() * LIFT), shape.clone()))))
                    .collect();
                Refit { assembly: assembly(&grid(side)), moves, side }
            },
            |input| input.assembly.place(input.moves.iter().cloned()),
            |input, output| {
                output.as_ref().map_err(|errors| Refused::joined("placement refused", errors))?;
                let elements = input.side.pow(2);
                let probes = (0..elements).map(|index| (center(index, input.side) + Vector3::new(0.1, 0.1, 10.0), -Vector3::z_axis(), ..)).collect_vec();
                let hits = rays::hits(&input.assembly, probes.par_iter().copied()).or_refuse("probe rays refused")?;
                iter::zip(0..elements, &hits).try_for_each(|(index, hit)| {
                    let hit = hit.as_ref().or_refuse("probe ray missed its element")?;
                    Refused::equal(hit.element, index.strict_cast::<usize>(), "element a probe ray strikes")?;
                    let lift = if index.is_multiple_of(MOVED) { LIFT } else { 0.0 };
                    Refused::near(hit.time_of_impact, 9.0 - lift, 1.0e-12, "probe ray time to the element top")
                })?;
                Ok(digest(hits.iter().flatten().map(|hit| hit.element.strict_cast::<u64>().to_le_bytes())))
            },
        )
        .pooled()
    });
    let hits = iproduct!(Order::VARIANTS, RAYS).map(|(&order, count)| {
        Case::new(
            Id::new("ray-hits", order.into(), Size::new(u64::from(count), "rays")),
            Throughput::Elements(u64::from(count)),
            move || {
                ray_batch(
                    count,
                    match order {
                        Order::Coherent => 1,
                        Order::Shuffled => SHUFFLE,
                    },
                )
            },
            |input| rays::hits(&input.assembly, input.rays.par_iter().copied()),
            |input, output| {
                let hits = output.as_ref().or_refuse("ray batch refused")?;
                Refused::equal(hits.len(), input.expected.len(), "one answer per ray")?;
                iter::zip(hits, &input.expected).try_for_each(|pair| match pair {
                    (Some(hit), &Some(element)) => {
                        let contact = center(element, SIDE) + Vector3::new(0.1, 0.1, 1.0);
                        Refused::equal(hit.element, element.strict_cast::<usize>(), "element a ray strikes")?;
                        Refused::near(hit.time_of_impact, 9.0, 1.0e-12, "ray time to the element top")?;
                        Refused::near((hit.normal - Vector3::z()).norm(), 0.0, 1.0e-12, "hit normal")?;
                        Refused::near((hit.point - contact).norm(), 0.0, 1.0e-12, "hit point")
                    }
                    (None, None) => Ok(()),
                    (Some(_), None) => Err(Refused::from("ray between elements struck one")),
                    (None, Some(_)) => Err(Refused::from("ray above an element missed it")),
                })?;
                Ok(digest(hits.iter().map(|hit| hit.as_ref().map_or(u64::MAX, |hit| hit.element.strict_cast::<u64>()).to_le_bytes())))
            },
        )
        .allocating(answered::<Option<Hit>>(count))
        .pooled()
    });
    let occlusions = RAYS.into_iter().map(|count| {
        Case::new(
            Id::new("ray-occluded", "shuffled", Size::new(u64::from(count), "rays")),
            Throughput::Elements(u64::from(count)),
            move || ray_batch(count, SHUFFLE),
            |input| rays::occluded(&input.assembly, input.rays.par_iter().copied()),
            |input, output| {
                let blocked = output.as_ref().or_refuse("ray batch refused")?;
                Refused::equal(blocked.len(), input.expected.len(), "one answer per ray")?;
                Refused::unless(iter::zip(blocked, &input.expected).all(|(&blocked, expected)| blocked == expected.is_some()), "occlusion differs from the grid's")?;
                Ok(digest([blocked.iter().filter(|&&blocked| blocked).count().strict_cast::<u64>().to_le_bytes()]))
            },
        )
        .allocating(answered::<bool>(count))
        .pooled()
    });
    let clashing = iproduct!(Clustering::VARIANTS, [128_u32, 16_384]).map(|(&clustering, count)| {
        Case::new(
            Id::new("clash", clustering.into(), Size::new(u64::from(count), "boxes")),
            Throughput::Elements(u64::from(count)),
            move || {
                let members = match clustering {
                    Clustering::Sparse => 2,
                    Clustering::Dense => 32,
                };
                let groups = count / members;
                let elements = boxes(iproduct!(0..groups, 0..members).map(|(group, member)| Isometry3::translation(f64::from(group) * 5.0, f64::from(member) * 0.01, 0.0)));
                let pairs = iproduct!(0..groups, 0..members, 0..members)
                    .filter(|&(_, left, right)| left < right)
                    .map(|(group, left, right)| ((group * members + left).strict_cast::<usize>(), (group * members + right).strict_cast::<usize>()))
                    .collect();
                Clusters { assembly: assembly(&elements), pairs }
            },
            |input| clashes(&input.assembly, None, as_const!(PositiveFinite, 0.0), |_, _| true),
            |input, output| {
                let found = output.as_ref().map_err(|errors| Refused::joined("clash query refused", errors))?;
                found.iter().try_for_each(|clash| match clash.interference {
                    Interference::Contact { dist, .. } => Refused::near(dist, ((clash.right - clash.left) as f64).mul_add(0.01, -2.0), 1.0e-10, "penetration depth of translated cuboids"),
                    Interference::Nested { .. } => Err(Refused::from("translated equal cuboids reported as nested")),
                })?;
                let pairs = found.iter().map(|clash| (clash.left, clash.right)).sorted_unstable().collect_vec();
                Refused::unless(pairs == input.pairs, "clash pairs differ from the within-cluster pairs")?;
                Ok(digest(pairs.iter().flat_map(|&pair| <[usize; 2]>::from(pair)).map(|index| index.strict_cast::<u64>().to_le_bytes())))
            },
        )
        .pooled()
    });
    let projections = PROBES.into_iter().map(|count| {
        Case::new(
            Id::new("point-project", "shuffled", Size::new(u64::from(count), "points")),
            Throughput::Elements(u64::from(count)),
            move || probes(count),
            |input| project(&input.assembly, &input.points, None),
            |input, output| {
                let found = output.as_ref().map_err(|errors| Refused::joined("projection refused", errors))?;
                Refused::equal(found.len(), input.expected.len(), "one projection per probe")?;
                iter::zip(found, &input.expected).try_for_each(|(found, expected)| checked_projection(found.as_ref().or_refuse("probe projected onto no element")?, expected))?;
                Ok(digest(found.iter().flatten().map(|found| found.element.strict_cast::<u64>().to_le_bytes())))
            },
        )
        .pooled()
    });
    let containments = PROBES.into_iter().map(|count| {
        Case::new(
            Id::new("point-contain", "shuffled", Size::new(u64::from(count), "points")),
            Throughput::Elements(u64::from(count)),
            move || probes(count),
            |input| containing(&input.assembly, &input.points, as_const!(PositiveFinite, 0.5)),
            |input, output| {
                let found = output.as_ref().or_refuse("containment refused")?;
                Refused::equal(found.len(), input.expected.len(), "one element set per probe")?;
                iter::zip(found, &input.expected).try_for_each(|(found, expected)| checked_projection(found.iter().exactly_one().ok().or_refuse("probe within reach of one element")?, expected))?;
                Ok(digest(found.iter().flatten().map(|found| found.element.strict_cast::<u64>().to_le_bytes())))
            },
        )
        .pooled()
    });
    let trees = [5_000_u32, 1_000_000].into_iter().map(|count| {
        Case::new(
            Id::new("kd-build", "uniform", Size::new(u64::from(count), "points")),
            Throughput::Elements(u64::from(count)),
            move || {
                let mut rng = ChaCha8Rng::seed_from_u64(SEED);
                iter::repeat_with(|| Point3::from(Vector3::from_fn(|_, _| rng.random::<f64>()))).take(count.strict_cast::<usize>()).collect_vec()
            },
            |points| NESlice::try_from_slice(points).map(|points| Cloud::new(&points)),
            |points, output| {
                let tree = output.as_ref().or_refuse("empty point cloud")?.as_ref().or_refuse("cloud refused")?.as_ref();
                Refused::equal(tree.size(), points.len(), "indexed point count")?;
                let found = tree.iter().sorted_unstable_by_key(|(item, _)| item.index).collect_vec();
                Refused::unless(
                    found.iter().enumerate().all(|(position, (item, coordinates))| item.index == position && item.point == points[position] && Point3::from(*coordinates) == points[position]),
                    "tree holds a source point twice, never, or moved",
                )?;
                Ok(digest([found.len().strict_cast::<u64>().to_le_bytes()]))
            },
        )
        .pooled()
    });
    let queries = iproduct!(Query::VARIANTS, [[50_u32, 100], [1_000, 1_000]]).map(|(&query, scanned @ [columns, rows])| {
        let id = Id::new("point-cloud", query.into(), Size::new(u64::from(columns) * u64::from(rows), "points"));
        let throughput = Throughput::Elements(u64::from(columns) * u64::from(rows));
        match query {
            Query::Knn => Case::new(
                id,
                throughput,
                move || {
                    let (points, tilt, mut rng) = scan(scanned);
                    let (queries, offsets) = points
                        .iter()
                        .map(|point| {
                            let nudge = Vector3::from_fn(|_, _| rng.random_range(-0.05..0.05));
                            (point + tilt * nudge, nudge.norm())
                        })
                        .unzip();
                    Neighbors { cloud: cloud(&points), queries, offsets }
                },
                |input| nearest(&input.cloud, &input.queries),
                |input, output| {
                    let found = output.as_ref().or_refuse("nearest query refused")?;
                    Refused::equal(found.len(), input.queries.len(), "one neighbor per query")?;
                    iter::zip(found, &input.offsets).enumerate().try_for_each(|(index, (neighbor, &offset))| {
                        Refused::equal(neighbor.item, index, "nearest point is the query's own scan point")?;
                        Refused::near(neighbor.distance, offset, 1.0e-9, "distance to the nearest point")
                    })?;
                    Ok(digest(found.iter().map(|neighbor| neighbor.item.strict_cast::<u64>().to_le_bytes())))
                },
            ),
            Query::Normals => Case::new(
                id,
                throughput,
                move || {
                    let (points, tilt, _) = scan(scanned);
                    Orientation { cloud: cloud(&points), points, viewpoint: tilt * Point3::new(0.0, 0.0, 10.0), normal: tilt * Vector3::z_axis() }
                },
                |input| normals(&input.cloud, &input.points, Neighborhood::Nearest { max_qty: NEIGHBORS }, Some(input.viewpoint)),
                |input, output| {
                    let found = output.as_ref().or_refuse("normal query refused")?;
                    Refused::equal(found.len(), input.points.len(), "one normal per query")?;
                    found.iter().try_for_each(|normal| {
                        Refused::near(
                            (normal.as_ref().or_refuse("planar neighborhood without a normal")?.into_inner() - input.normal.into_inner()).norm(),
                            0.0,
                            1.0e-6,
                            "normal against the scan plane's",
                        )
                    })?;
                    Ok(digest([found.len().strict_cast::<u64>().to_le_bytes()]))
                },
            ),
        }
        .pooled()
    });
    let registrations = iproduct!(Fit::VARIANTS, [5_000_u32, 500_000]).map(|(&fit, count)| {
        Case::new(
            Id::new("icp", fit.into(), Size::new(u64::from(count), "points")),
            Throughput::Elements(u64::from(count)),
            move || {
                let mut rng = ChaCha8Rng::seed_from_u64(SEED);
                let source = (0..count)
                    .map(|index| {
                        let (x, y) = (f64::from(index % 100), f64::from(index / 100 % 100));
                        Point3::new(x, y, 0.2_f64.mul_add((x * y).sin(), f64::from(index / 10_000))) + Vector3::from_fn(|_, _| rng.random_range(0.0..0.125))
                    })
                    .collect_vec();
                let truth = Isometry3::new(Vector3::new(0.17, -0.12, 0.08), Vector3::new(0.0007, -0.0011, 0.0013));
                Alignment {
                    cloud: cloud(&source.iter().map(|point| truth * point).collect_vec()),
                    source,
                    truth,
                    icp: Icp {
                        iterations: const { NonZero::new(50).unwrap() },
                        tolerance: must(OpenUnitInterval::try_new(1.0e-10)),
                        metric: match fit {
                            Fit::Point => Metric::Point,
                            Fit::Plane => Metric::Plane(Neighborhood::Nearest { max_qty: NEIGHBORS }),
                        },
                        ..
                    },
                }
            },
            |input| NESlice::try_from_slice(&input.source).map(|source| register(Target::Cloud(&input.cloud), source, Isometry3::identity(), input.icp).try_fold(None, |_, step| step.map(Some))),
            |input, output| {
                let registration = output
                    .as_ref()
                    .or_refuse("empty registration source")?
                    .as_ref()
                    .map_err(|errors| Refused::joined("registration refused", errors))?
                    .as_ref()
                    .or_refuse("registration ran no iteration")?;
                Refused::equal(registration.matched.get(), input.source.len(), "matched source points")?;
                Refused::unless(registration.converged, "registration stopped unconverged")?;
                Refused::near(registration.rms, 0.0, 1.0e-8, "registration residual")?;
                Refused::near((registration.pose.translation.vector - input.truth.translation.vector).norm(), 0.0, 1.0e-7, "recovered translation")?;
                Refused::near(registration.pose.rotation.angle_to(&input.truth.rotation), 0.0, 1.0e-7, "recovered rotation")?;
                Ok(digest([registration.matched.get(), registration.iterations.get()].map(|length| length.strict_cast::<u64>().to_le_bytes())))
            },
        )
        .pooled()
    });
    builds.chain(refits).chain(hits).chain(occlusions).chain(clashing).chain(projections).chain(containments).chain(trees).chain(queries).chain(registrations)
}
