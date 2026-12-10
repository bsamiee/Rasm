use core::hint::black_box;
use core::num::NonZero;
use core::ops::RangeFull;

use itertools::Itertools as _;
use nalgebra::{Isometry3, Point3, Unit, Vector3};
use nonempty_collections::NESlice;
use parry3d_f64::partitioning::{Bvh, BvhBuildStrategy};
use parry3d_f64::shape::SharedShape;
use rasm_bench::{SeededRng, digest_chunks, must};
use rasm_proximity::{Assembly, Clash, Cloud, Icp, Interference, Registration, Target, clashes, rays, register as icp};
use rasm_stats::OpenUnitInterval;
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::tf64::PositiveFinite;

use super::{AllocationGate, Runner, close, describe_errors};

// --- [TYPES] ---------------------------------------------------------------------------

type RayInput = (Point3<f64>, Unit<Vector3<f64>>, RangeFull);

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIDE: u32 = 128;
const SPACING: f64 = 3.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn assembly(elements: &[(Isometry3<f64>, SharedShape)]) -> Assembly { must(Assembly::new(BvhBuildStrategy::Binned, elements.iter().cloned()).map_err(describe_errors)) }

fn boxes(centers: impl Iterator<Item = Isometry3<f64>>) -> Vec<(Isometry3<f64>, SharedShape)> {
    let shape = SharedShape::cuboid(1.0, 1.0, 1.0);
    centers.map(|placement| (placement, shape.clone())).collect()
}

fn grid(side: u32) -> Vec<(Isometry3<f64>, SharedShape)> { boxes((0..side.pow(2)).map(|index| Isometry3::translation(f64::from(index % side) * SPACING, f64::from(index / side) * SPACING, 0.0))) }

fn ray_inputs(order: impl IntoIterator<Item = u32>) -> (Vec<RayInput>, Vec<u64>) {
    order
        .into_iter()
        .map(|index| {
            let element = index % SIDE.pow(2);
            let miss = index % 5 == 0;
            let x = f64::from(element % SIDE).mul_add(SPACING, if miss { 1.5 } else { 0.1 });
            let y = f64::from(element / SIDE).mul_add(SPACING, 0.1);
            ((Point3::new(x, y, 10.0), -Vector3::z_axis(), ..), if miss { u64::MAX } else { u64::from(element) })
        })
        .unzip()
}

fn bvh_case(runner: &mut impl Runner, side: u32) {
    runner.case(format!("proximity/bvh/build/{}-boxes", side.pow(2)), AllocationGate::Balanced, move || {
        let elements = grid(side);
        (
            move || assembly(black_box(&elements)),
            move |built: &Assembly| {
                let bvh: &Bvh = built.as_ref();
                assert_eq!(bvh.leaf_count(), side.pow(2), "all boxes are indexed");
                let bounds = bvh.root_aabb();
                let farthest = f64::from(side - 1).mul_add(SPACING, 1.0);
                close((Point3::from(bounds.mins) - Point3::new(-1.0, -1.0, -1.0)).norm(), 0.0, 1.0e-12);
                close((Point3::from(bounds.maxs) - Point3::new(farthest, farthest, 1.0)).norm(), 0.0, 1.0e-12);
                let actual = digest_chunks(
                    bvh.leaves(|_| true)
                        .sorted_unstable()
                        .map(|index| {
                            let leaf_bounds = must(bvh.leaf_node(index).ok_or("BVH leaf has no node")).aabb();
                            let center = Point3::new(f64::from(index % side) * SPACING, f64::from(index / side) * SPACING, 0.0);
                            close((Point3::from(leaf_bounds.mins) - center + Vector3::repeat(1.0)).norm(), 0.0, 1.0e-12);
                            close((Point3::from(leaf_bounds.maxs) - center - Vector3::repeat(1.0)).norm(), 0.0, 1.0e-12);
                            u64::from(index)
                        })
                        .map(u64::to_le_bytes),
                );
                must(rasm_bench::assert_digest(digest_chunks((0..side.pow(2)).map(u64::from).map(u64::to_le_bytes)), actual));
                actual
            },
        )
    });
}

fn ray_case(runner: &mut impl Runner, count: u32, regime: &str, stride: u32) {
    runner.case(format!("proximity/rays/{regime}/{count}-rays"), AllocationGate::RayBatch, move || {
        let bvh = assembly(&grid(SIDE));
        let (inputs, expected) = ray_inputs((0..count).map(|index| must(u32::try_from(u64::from(index) * u64::from(stride) % u64::from(count)))));
        (
            move || must(rays::hits(black_box(&bvh), black_box(inputs.as_slice()).par_iter().copied())),
            move |hits: &Vec<Option<rays::Hit>>| {
                assert_eq!(hits.len(), count as usize, "every ray receives one result");
                assert_eq!(hits.iter().flatten().count(), (count * 4 / 5) as usize, "five-ray groups contain one guaranteed miss");
                for hit in hits.iter().flatten() {
                    close(hit.time_of_impact, 9.0, 1.0e-12);
                    close((hit.normal - Vector3::z()).norm(), 0.0, 1.0e-12);
                    let element = must(u32::try_from(hit.element));
                    let contact = Point3::new(f64::from(element % SIDE).mul_add(SPACING, 0.1), f64::from(element / SIDE).mul_add(SPACING, 0.1), 1.0);
                    close((hit.point - contact).norm(), 0.0, 1.0e-12);
                }
                let actual = digest_chunks(hits.iter().map(|hit| hit.as_ref().map_or(u64::MAX, |hit| hit.element as u64)).map(u64::to_le_bytes));
                must(rasm_bench::assert_digest(digest_chunks(expected.iter().copied().map(u64::to_le_bytes)), actual));
                actual
            },
        )
    });
}

fn icp_case(runner: &mut impl Runner, count: usize) {
    runner.case(format!("proximity/icp/{count}-points"), AllocationGate::Balanced, move || {
        let mut rng = SeededRng::new(42);
        let source = (0..count)
            .map(|index| {
                let jitter = Vector3::new(rng.next_f64(), rng.next_f64(), rng.next_f64()) * 0.125;
                let x = nalgebra::convert::<usize, f64>(index % 100);
                let y = nalgebra::convert::<usize, f64>((index / 100) % 100);
                let z = 0.2_f64.mul_add((x * y).sin(), nalgebra::convert::<usize, f64>(index / 10_000));
                Point3::new(x, y, z) + jitter
            })
            .collect::<Vec<_>>();
        let truth = Isometry3::new(Vector3::new(0.17, -0.12, 0.08), Vector3::new(0.0007, -0.0011, 0.0013));
        let target = source.iter().map(|point| truth * point).collect::<Vec<_>>();
        let cloud = must(Cloud::new(&must(NESlice::try_from_slice(&target).ok_or("empty target"))));
        let options = Icp { iterations: must(NonZero::new(30).ok_or("zero iterations")), tolerance: must(OpenUnitInterval::try_new(1.0e-10)), .. };
        (
            move || {
                let source = must(NESlice::try_from_slice(black_box(&source)).ok_or("empty source"));
                must(must(icp(Target::Cloud(black_box(&cloud)), source, Isometry3::identity(), options).try_fold(None, |_, step| step.map(Some)).map_err(describe_errors)).ok_or("no ICP iteration"))
            },
            move |result: &Registration| {
                assert_eq!(result.matched.get(), count, "all input points must register");
                assert!(result.converged, "ICP failed to converge");
                close(result.rms, 0.0, 1.0e-8);
                close((result.pose.translation.vector - truth.translation.vector).norm(), 0.0, 1.0e-8);
                close(result.pose.rotation.angle_to(&truth.rotation), 0.0, 1.0e-8);
                digest_chunks([result.matched.get() as u64, u64::from(result.converged)].map(u64::to_le_bytes))
            },
        )
    });
}

fn broadphase_case(runner: &mut impl Runner, count: usize, regime: &str, members: usize) {
    runner.case(format!("proximity/broadphase/{regime}/{count}-boxes"), AllocationGate::Balanced, move || {
        let groups = count / members;
        let bvh = assembly(&boxes(
            (0..groups).cartesian_product(0..members).map(|(group, member)| Isometry3::translation(nalgebra::convert::<usize, f64>(group) * 5.0, nalgebra::convert::<usize, f64>(member) * 0.01, 0.0)),
        ));
        let clearance = must(PositiveFinite::new(0.0));
        let expected = groups * members * (members - 1) / 2;
        (
            move || must(clashes(black_box(&bvh), None, clearance, |_, _| true).map_err(describe_errors)),
            move |pairs: &Vec<Clash>| {
                assert_eq!(pairs.len(), expected, "analytic within-cluster pair total");
                assert!(pairs.iter().all(|pair| pair.left < pair.right && pair.left / members == pair.right / members), "no intercluster or reversed pairs");
                for pair in pairs {
                    let depth = match pair.interference {
                        Interference::Contact { dist, .. } => Some(dist),
                        Interference::Nested { .. } => None,
                    };
                    close(must(depth.ok_or("equal-sized, translated cuboids must intersect, not nest")), nalgebra::convert::<usize, f64>(pair.right - pair.left).mul_add(0.01, -2.0), 1.0e-10);
                }
                let expected_pairs = (0..groups).flat_map(|group| (0..members).flat_map(move |left| (left + 1..members).map(move |right| (group * members + left, group * members + right))));
                let actual = digest_chunks(pairs.iter().map(|pair| (pair.left, pair.right)).sorted_unstable().flat_map(|(left, right)| [left as u64, right as u64]).map(u64::to_le_bytes));
                must(rasm_bench::assert_digest(digest_chunks(expected_pairs.flat_map(|(left, right)| [left as u64, right as u64]).map(u64::to_le_bytes)), actual));
                actual
            },
        )
    });
}

pub(super) fn register(runner: &mut impl Runner) {
    for side in [16_u32, SIDE] {
        bvh_case(runner, side);
    }
    for (count, (regime, stride)) in itertools::iproduct!([1_000_u32, 100_000], [("coherent", 1_u32), ("shuffled", 65_537)]) {
        ray_case(runner, count, regime, stride);
    }
    for count in [5_000_usize, 100_000] {
        icp_case(runner, count);
    }
    for (count, (regime, members)) in itertools::iproduct!([512_usize, 8_192], [("sparse", 2_usize), ("dense", 32)]) {
        broadphase_case(runner, count, regime, members);
    }
}
