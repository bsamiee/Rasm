use core::num::NonZero;
use core::ops::RangeFull;
use core::{iter, mem};

use itertools::{Itertools as _, iproduct, izip};
use nalgebra::{Isometry3, Point3, Rotation3, Unit, Vector3};
use nonempty_collections::NESlice;
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, digest, must};
use rasm_proximity::cloud::{Cloud, Decomposition, Neighborhood};
use rasm_proximity::contacts::{Interference, clashes};
use rasm_proximity::projections::{Projection, containing, project};
use rasm_proximity::rays::RayQuery;
use rasm_proximity::registration::{Icp, Target, register};
use rasm_proximity::{Assembly, rays};
use rasm_stats::OpenUnitInterval;
use rayon::iter::{IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;

// --- [VALUES] --------------------------------------------------------------------------

const LIFT: f64 = 0.5;
const MOVED: u32 = 8;
const SIDE: u32 = 128;
const SPACING: f64 = 3.0;

const DEPTH: f64 = 0.25;
const PROBES: [u32; 2] = [1_000, 100_000];
const RAYS: [u32; 2] = [1_000, 100_000];
const SHUFFLE: u32 = 65_537;

const JITTER: f64 = 0.1;
const NEIGHBORS: NonZero<usize> = NonZero::new(8).unwrap();
const SCANS: [[u32; 2]; 2] = [[50, 100], [1_000, 1_000]];
const SEED: u64 = 42;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone)]
struct Refit {
    assembly: Assembly,
    moves: Vec<(usize, Option<(Isometry3<f64>, SharedShape)>)>,
    side: u32,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Order {
    Coherent,
    Shuffled,
}

struct Casting {
    assembly: Assembly,
    rays: Vec<(Point3<f64>, Unit<Vector3<f64>>, RangeFull)>,
    expected: Vec<Option<u32>>,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Clustering {
    Sparse,
    Dense,
}

struct Clusters {
    assembly: Assembly,
    groups: u32,
    members: u32,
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

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Fit {
    Point,
    Plane,
}

struct Alignment {
    cloud: Cloud,
    source: Vec<Point3<f64>>,
    truth: Isometry3<f64>,
    fit: Fit,
    icp: Icp,
}

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [ASSEMBLIES]

fn grid(side: u32) -> Assembly { boxes((0..side.pow(2)).map(|index| Isometry3::from(center(index, side)))) }
fn center(index: u32, side: u32) -> Point3<f64> { Point3::new(f64::from(index % side) * SPACING, f64::from(index / side) * SPACING, 0.0) }

fn boxes(placements: impl Iterator<Item = Isometry3<f64>>) -> Assembly {
    let shape = SharedShape::cuboid(1.0, 1.0, 1.0);
    must(Assembly::new(BvhBuildStrategy::Binned, placements.map(|placed| (placed, shape.clone()))).map_err(Refused::joining("assembly refused")))
}

fn ray_batch(count: u32, stride: u32) -> Casting {
    let (rays, expected) = (0..count)
        .map(|index| (u64::from(index) * u64::from(stride) % u64::from(count)).strict_cast::<u32>())
        .map(|index| {
            let element = index % SIDE.pow(2);
            let (offset, expected) = match index % 5 {
                0 => (1.5, None),
                _ => (0.1, Some(element)),
            };
            let origin = center(element, SIDE) + Vector3::new(offset, 0.1, 10.0);
            ((origin, -Vector3::z_axis(), ..), expected)
        })
        .unzip();
    Casting { assembly: grid(SIDE), rays, expected }
}

fn probes(count: u32) -> Probes {
    let mut rng = ChaCha8Rng::seed_from_u64(SEED);
    let (points, expected) = iter::zip(0..count, [DEPTH, -DEPTH].into_iter().cycle())
        .map(|(index, depth)| {
            let element = (u64::from(index) * u64::from(SHUFFLE) % u64::from(SIDE.pow(2))).strict_cast::<u32>();
            let surface = center(element, SIDE) + Vector3::new(rng.random_range(-0.5..0.5), rng.random_range(-0.5..0.5), 1.0);
            (surface + Vector3::z() * depth, (element.strict_cast::<usize>(), surface, depth))
        })
        .unzip();
    Probes { assembly: grid(SIDE), points, expected }
}

fn projected_element(found: &Projection, &(element, surface, depth): &(usize, Point3<f64>, f64)) -> Result<[u8; 8], Refused> {
    Refused::equal(found.element, element, "element nearest a probe")?;
    Refused::near((found.point - surface).norm(), 0.0, 1.0e-12, "projected point on the element top")?;
    Refused::near(found.distance, depth, 1.0e-12, "signed distance to the element top")?;
    Ok(found.element.strict_cast::<u64>().to_le_bytes())
}

// --- [POINT_CLOUDS]

fn scan([columns, rows]: [u32; 2], rng: &mut ChaCha8Rng) -> (Vec<Point3<f64>>, Rotation3<f64>) {
    let tilt = Rotation3::from_euler_angles(0.3, -0.2, 0.5);
    let points = iproduct!(0..rows, 0..columns)
        .map(|(row, column)| tilt * Point3::new(f64::from(column) + rng.random_range(-JITTER..JITTER), f64::from(row) + rng.random_range(-JITTER..JITTER), 0.0))
        .collect();
    (points, tilt)
}

fn cloud(points: &[Point3<f64>]) -> Cloud { must(Cloud::new(&must(NESlice::try_from_slice(points).ok_or("empty point cloud")))) }

// --- [BENCHMARKS] ----------------------------------------------------------------------

// --- [ASSEMBLIES]

fn bvh_refit() -> impl Iterator<Item = Case> {
    Case::mutating(
        [12_u32, 128],
        |side| Id::count("bvh-refit", "moved-subset", u64::from(side).pow(2), "boxes"),
        |side| {
            let shape = SharedShape::cuboid(1.0, 1.0, 1.0);
            let moves = (0..side.pow(2))
                .step_by(MOVED.strict_cast::<usize>())
                .map(|index| (index.strict_cast::<usize>(), Some((Isometry3::from(center(index, side) + Vector3::z() * LIFT), shape.clone()))))
                .collect();
            Refit { assembly: grid(side), moves, side }
        },
        |Refit { assembly, moves, .. }| assembly.place(mem::take(moves)),
        |input, output| {
            output.as_ref().map_err(Refused::joining("placement refused"))?;
            let elements = input.side.pow(2);
            let probes = (0..elements).into_par_iter().map(|index| (center(index, input.side) + Vector3::new(0.1, 0.1, 10.0), -Vector3::z_axis(), ..));
            let hits = rays::query(&input.assembly, probes, RayQuery::first).or_refuse("probe rays refused")?;
            iter::zip(0..elements, &hits).try_for_each(|(index, hit)| {
                let hit = hit.as_ref().or_refuse("probe ray missed its element")?;
                Refused::equal(hit.element, index.strict_cast::<usize>(), "element a probe ray strikes")?;
                let height = match index % MOVED {
                    0 => 1.0 + LIFT,
                    _ => 1.0,
                };
                Refused::near(hit.time_of_impact, 10.0 - height, 1.0e-12, "probe ray time to the element top")
            })?;
            Ok(digest(hits.iter().flatten().map(|hit| hit.element.strict_cast::<u64>().to_le_bytes())))
        },
    )
}

fn ray_hits() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Order::VARIANTS, RAYS),
        |(&order, count)| Id::count("ray-hits", order.into(), count, "rays"),
        |(&order, count)| {
            ray_batch(count, match order {
                Order::Coherent => 1,
                Order::Shuffled => SHUFFLE,
            })
        },
        |input| rays::query(&input.assembly, input.rays.par_iter().copied(), RayQuery::first),
        |input, output| {
            let hits = output.as_ref().or_refuse("ray batch refused")?;
            Refused::equal(hits.len(), input.expected.len(), "one answer per ray")?;
            izip!(hits, &input.expected, &input.rays)
                .map(|(hit, &element, (origin, direction, _))| match (hit, element) {
                    (None, None) => Ok(u64::MAX.to_le_bytes()),
                    (Some(_), None) => Err(Refused::from("ray between elements struck one")),
                    (None, Some(_)) => Err(Refused::from("ray above an element missed it")),
                    (Some(hit), Some(element)) => {
                        let travel = origin.z - 1.0;
                        let contact = origin + direction.as_ref() * travel;
                        Refused::equal(hit.element, element.strict_cast::<usize>(), "element a ray strikes")?;
                        Refused::near(hit.time_of_impact, travel, 1.0e-12, "ray time to the element top")?;
                        Refused::near((hit.normal - Vector3::z()).norm(), 0.0, 1.0e-12, "hit normal")?;
                        Refused::near((hit.point - contact).norm(), 0.0, 1.0e-12, "hit point")?;
                        Ok(hit.element.strict_cast::<u64>().to_le_bytes())
                    }
                })
                .process_results(|elements| digest(elements))
        },
    )
}

fn ray_occluded() -> impl Iterator<Item = Case> {
    Case::new(
        RAYS,
        |count| Id::count("ray-occluded", "shuffled", count, "rays"),
        |count| ray_batch(count, SHUFFLE),
        |input| rays::query(&input.assembly, input.rays.par_iter().copied(), RayQuery::occluded),
        |input, output| {
            let blocked = output.as_ref().or_refuse("ray batch refused")?;
            Refused::equal(blocked.len(), input.expected.len(), "one answer per ray")?;
            Refused::unless(iter::zip(blocked, &input.expected).all(|(&blocked, expected)| blocked == expected.is_some()), "occlusion differs from the grid's")?;
            Ok(digest([blocked.iter().filter(|&&blocked| blocked).count().strict_cast::<u64>().to_le_bytes()]))
        },
    )
}

fn clash() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Clustering::VARIANTS, [128_u32, 16_384]),
        |(&clustering, count)| Id::count("clash", clustering.into(), count, "boxes"),
        |(&clustering, count)| {
            let members = match clustering {
                Clustering::Sparse => 2,
                Clustering::Dense => 32,
            };
            let groups = count / members;
            let assembly = boxes(iproduct!(0..groups, 0..members).map(|(group, member)| Isometry3::translation(f64::from(group) * 5.0, f64::from(member) * 0.01, 0.0)));
            Clusters { assembly, groups, members }
        },
        |input| clashes(&input.assembly, None, as_const!(PositiveFinite, 0.0), |_, _| true),
        |input, output| {
            let found = output.as_ref().map_err(Refused::joining("clash query refused"))?;
            found.iter().try_for_each(|clash| match clash.interference {
                Interference::Contact { dist, .. } => Refused::near(dist, ((clash.right - clash.left) as f64).mul_add(0.01, -2.0), 1.0e-10, "penetration depth of translated cuboids"),
                Interference::Nested { .. } => Err(Refused::from("translated equal cuboids reported as nested")),
            })?;
            let pairs = found.iter().map(|clash| (clash.left, clash.right)).sorted_unstable().collect_vec();
            let expected = iproduct!(0..input.groups, 0..input.members).flat_map(|(group, left)| {
                let base = group * input.members;
                (left + 1..input.members).map(move |right| ((base + left).strict_cast::<usize>(), (base + right).strict_cast::<usize>()))
            });
            Refused::unless(pairs.iter().copied().eq(expected), "clash pairs differ from the within-cluster pairs")?;
            Ok(digest(pairs.iter().flat_map(|&pair| <[usize; 2]>::from(pair)).map(|index| index.strict_cast::<u64>().to_le_bytes())))
        },
    )
}

fn point_project() -> impl Iterator<Item = Case> {
    Case::new(
        PROBES,
        |count| Id::count("point-project", "shuffled", count, "points"),
        probes,
        |input| project(&input.assembly, &input.points, None),
        |input, output| {
            let found = output.as_ref().map_err(Refused::joining("projection refused"))?;
            Refused::equal(found.len(), input.expected.len(), "one projection per probe")?;
            iter::zip(found, &input.expected)
                .map(|(found, expected)| projected_element(found.as_ref().or_refuse("probe projected onto no element")?, expected))
                .process_results(|elements| digest(elements))
        },
    )
}

fn point_contain() -> impl Iterator<Item = Case> {
    Case::new(
        PROBES,
        |count| Id::count("point-contain", "shuffled", count, "points"),
        probes,
        |input| containing(&input.assembly, &input.points, as_const!(PositiveFinite, 0.5)),
        |input, output| {
            let found = output.as_ref().or_refuse("containment refused")?;
            Refused::equal(found.len(), input.expected.len(), "one element set per probe")?;
            iter::zip(found, &input.expected)
                .map(|(found, expected)| projected_element(found.iter().exactly_one().ok().or_refuse("probe within reach of one element")?, expected))
                .process_results(|elements| digest(elements))
        },
    )
}

// --- [POINT_CLOUDS]

fn kd_build() -> impl Iterator<Item = Case> {
    Case::new(
        [5_000_u32, 1_000_000],
        |count| Id::count("kd-build", "uniform", count, "points"),
        |count| {
            let mut rng = ChaCha8Rng::seed_from_u64(SEED);
            iter::repeat_with(|| Point3::from([(); 3].map(|()| rng.random::<f64>()))).take(count.strict_cast::<usize>()).collect_vec()
        },
        |points| NESlice::try_from_slice(points).map(|points| Cloud::new(&points)),
        |points, output| {
            let cloud = output.as_ref().or_refuse("empty point cloud")?.as_ref().or_refuse("cloud refused")?;
            Refused::equal(cloud.point_count(), points.len(), "indexed point count")?;
            let mut seen = vec![false; points.len()];
            Refused::unless(
                cloud.points().all(|(index, coordinates)| points.get(index) == Some(&coordinates) && !mem::replace(&mut seen[index], true)) && seen.into_iter().all(|indexed| indexed),
                "tree holds a source point twice, never, or moved",
            )?;
            Ok(digest([points.len().strict_cast::<u64>().to_le_bytes()]))
        },
    )
}

fn knn() -> impl Iterator<Item = Case> {
    Case::new(
        SCANS,
        |[columns, rows]| Id::count("point-cloud", "knn", u64::from(columns) * u64::from(rows), "points"),
        |scanned| {
            let mut rng = ChaCha8Rng::seed_from_u64(SEED);
            let (points, tilt) = scan(scanned, &mut rng);
            let (queries, offsets) = iter::zip(&points, iter::repeat_with(|| rng.random_range(-0.05..0.05)).tuples())
                .map(|(point, (x, y, z))| {
                    let nudge = Vector3::new(x, y, z);
                    (point + tilt * nudge, nudge.norm())
                })
                .unzip();
            Neighbors { cloud: cloud(&points), queries, offsets }
        },
        |input| input.cloud.nearest(&input.queries),
        |input, output| {
            let found = output.as_ref().or_refuse("nearest query refused")?;
            Refused::equal(found.len(), input.queries.len(), "one neighbor per query")?;
            iter::zip(found, &input.offsets)
                .enumerate()
                .map(|(index, (neighbor, &offset))| {
                    Refused::equal(neighbor.item, index, "nearest point is the query's own scan point")?;
                    Refused::near(neighbor.distance, offset, 1.0e-9, "distance to the nearest point")?;
                    Ok(neighbor.item.strict_cast::<u64>().to_le_bytes())
                })
                .process_results(|elements| digest(elements))
        },
    )
}

fn normals() -> impl Iterator<Item = Case> {
    Case::new(
        SCANS,
        |[columns, rows]| Id::count("point-cloud", "normals", u64::from(columns) * u64::from(rows), "points"),
        |scanned| {
            let (points, tilt) = scan(scanned, &mut ChaCha8Rng::seed_from_u64(SEED));
            Orientation { cloud: cloud(&points), points, viewpoint: tilt * Point3::new(0.0, 0.0, 10.0), normal: tilt * Vector3::z_axis() }
        },
        |input| input.cloud.normals(&input.points, Neighborhood::Nearest { max_qty: NEIGHBORS }, Decomposition { .. }, Some(input.viewpoint)),
        |input, output| {
            let found = output.as_ref().or_refuse("normal query refused")?;
            Refused::equal(found.len(), input.points.len(), "one normal per query")?;
            found.iter().try_for_each(|normal| {
                Refused::near((normal.as_ref().or_refuse("planar neighborhood without a normal")?.into_inner() - input.normal.into_inner()).norm(), 0.0, 1.0e-6, "normal against the scan plane's")
            })?;
            Ok(digest([found.len().strict_cast::<u64>().to_le_bytes()]))
        },
    )
}

fn icp() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Fit::VARIANTS, [5_000_u32, 500_000]),
        |(&fit, count)| Id::count("icp", fit.into(), count, "points"),
        |(&fit, count)| {
            let mut rng = ChaCha8Rng::seed_from_u64(SEED);
            let source = iter::zip(0..count, iter::repeat_with(|| rng.random_range(0.0..0.125)).tuples())
                .map(|(index, (dx, dy, dz))| {
                    let (x, y) = (f64::from(index % 100), f64::from(index / 100 % 100));
                    Point3::new(x, y, 0.2_f64.mul_add((x * y).sin(), f64::from(index / 10_000))) + Vector3::new(dx, dy, dz)
                })
                .collect_vec();
            let truth = Isometry3::new(Vector3::new(0.17, -0.12, 0.08), Vector3::new(0.0007, -0.0011, 0.0013));
            Alignment {
                cloud: cloud(&source.iter().map(|point| truth * point).collect_vec()),
                source,
                truth,
                fit,
                icp: Icp { iterations: const { NonZero::new(50).unwrap() }, tolerance: must(OpenUnitInterval::try_new(1.0e-10)), .. },
            }
        },
        |input| {
            let source = NESlice::try_from_slice(&input.source)?;
            let target = match input.fit {
                Fit::Point => Target::Cloud(&input.cloud),
                Fit::Plane => Target::CloudPlanes(&input.cloud, Neighborhood::Nearest { max_qty: NEIGHBORS }),
            };
            Some(register(target, source, Isometry3::identity(), input.icp).try_fold(None, |_, step| step.map(Some)))
        },
        |input, output| {
            let registration =
                output.as_ref().or_refuse("empty registration source")?.as_ref().map_err(Refused::joining("registration refused"))?.as_ref().or_refuse("registration ran no iteration")?;
            Refused::equal(registration.matched.get(), input.source.len(), "matched source points")?;
            Refused::unless(registration.converged, "registration stopped unconverged")?;
            Refused::near(registration.rms, 0.0, 1.0e-8, "registration residual")?;
            Refused::near((registration.pose.translation.vector - input.truth.translation.vector).norm(), 0.0, 1.0e-7, "recovered translation")?;
            Refused::near(registration.pose.rotation.angle_to(&input.truth.rotation), 0.0, 1.0e-7, "recovered rotation")?;
            Ok(digest([registration.matched.get(), registration.iterations.get()].map(|length| length.strict_cast::<u64>().to_le_bytes())))
        },
    )
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    bvh_refit().chain(ray_hits()).chain(ray_occluded()).chain(clash()).chain(point_project()).chain(point_contain()).chain(kd_build()).chain(knn()).chain(normals()).chain(icp()).map(Case::pooled)
}
