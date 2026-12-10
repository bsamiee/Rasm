use core::hint::black_box;
use core::num::NonZero;
use core::ops::RangeFull;

use nalgebra::{Isometry3, Point3, Unit, Vector3};
use nonempty_collections::{NESlice, NEVec};
use parry3d_f64::partitioning::{Bvh, BvhBuildStrategy};
use parry3d_f64::shape::SharedShape;
use rasm_bench::{SeededRng, must};
use rasm_proximity::{Assembly, Clash, Cloud, Icp, Registration, Target, clashes, rays, register as icp};
use rasm_stats::OpenUnitInterval;
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::tf64::PositiveFinite;

use super::{AllocationGate, Runner, close, digest};

// --- [TYPES] ---------------------------------------------------------------------------

type RayInput = (Point3<f64>, Unit<Vector3<f64>>, RangeFull);

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIDE: u32 = 128;
const SPACING: f64 = 3.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn assembly(elements: &[(Isometry3<f64>, SharedShape)]) -> Assembly { must(Assembly::new(BvhBuildStrategy::Binned, elements.iter().cloned()).map_err(first_error)) }

fn first_error<E>(errors: NEVec<E>) -> String
where E: core::fmt::Display {
    errors.first().to_string()
}

fn grid(side: u32) -> Vec<(Isometry3<f64>, SharedShape)> {
    let shape = SharedShape::cuboid(1.0, 1.0, 1.0);
    (0..side.pow(2))
        .map(|index| {
            let x = f64::from(index % side) * SPACING;
            let y = f64::from(index / side) * SPACING;
            (Isometry3::translation(x, y, 0.0), shape.clone())
        })
        .collect()
}

fn input(order: impl IntoIterator<Item = u32>) -> (Vec<RayInput>, Vec<u64>) {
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

pub(super) fn register(runner: &mut impl Runner) {
    for side in [16_u32, SIDE] {
        runner.case(format!("proximity/bvh/build/{}-boxes", side.pow(2)), AllocationGate::Balanced, move || {
            let elements = grid(side);
            (
                move || assembly(black_box(&elements)),
                move |built: &Assembly| {
                    let bvh: &Bvh = built.as_ref();
                    assert_eq!(bvh.leaf_count(), side.pow(2), "all boxes are indexed");
                    let bounds = bvh.root_aabb();
                    close(bounds.mins.x, -1.0, 1.0e-12);
                    close(bounds.maxs.y, f64::from(side - 1).mul_add(SPACING, 1.0), 1.0e-12);
                    digest([u64::from(side.pow(2))])
                },
            )
        });
    }
    for (count, (regime, stride)) in itertools::iproduct!([1_000_u32, 100_000], [("coherent", 1_u32), ("shuffled", 65_537)]) {
        runner.case(format!("proximity/rays/{regime}/{count}-rays"), AllocationGate::RayBatch, move || {
            let bvh = assembly(&grid(SIDE));
            let (inputs, expected) = input((0..count).map(|index| must(u32::try_from(u64::from(index) * u64::from(stride) % u64::from(count)))));
            (
                move || must(rays::hits(black_box(&bvh), black_box(inputs.as_slice()).par_iter().copied())),
                move |hits: &Vec<Option<rays::Hit>>| {
                    assert_eq!(hits.len(), count as usize, "every ray receives one result");
                    assert_eq!(hits.iter().flatten().count(), (count * 4 / 5) as usize, "five-ray groups contain one guaranteed miss");
                    for hit in hits.iter().flatten() {
                        close(hit.time_of_impact, 9.0, 1.0e-12);
                        close(hit.normal.z, 1.0, 1.0e-12);
                    }
                    let actual = digest(hits.iter().map(|hit| hit.as_ref().map_or(u64::MAX, |hit| hit.element as u64)));
                    must(rasm_bench::assert_digest(digest(expected.iter().copied()), actual));
                    actual
                },
            )
        });
    }
    for count in [5_000_usize, 100_000] {
        runner.case(format!("proximity/icp/{count}-points"), AllocationGate::Balanced, move || {
            let mut rng = SeededRng::new(42);
            let source = (0..count)
                .map(|index| {
                    let jitter = Vector3::new(rng.next_f64(), rng.next_f64(), rng.next_f64()) * 0.125;
                    let x = nalgebra::convert::<usize, f64>(index % 100);
                    let y = nalgebra::convert::<usize, f64>((index / 100) % 100);
                    let z = nalgebra::convert::<usize, f64>(index / 10_000) + 0.2 * (x * y).sin();
                    Point3::new(x, y, z) + jitter
                })
                .collect::<Vec<_>>();
            let truth = Isometry3::translation(0.17, -0.12, 0.08);
            let target = source.iter().map(|point| truth * point).collect::<Vec<_>>();
            let cloud = must(Cloud::new(&must(NESlice::try_from_slice(&target).ok_or("empty target"))));
            let options = Icp { iterations: must(NonZero::new(30).ok_or("zero iterations")), tolerance: must(OpenUnitInterval::try_new(1.0e-10)), .. };
            (
                move || {
                    let source = must(NESlice::try_from_slice(black_box(&source)).ok_or("empty source"));
                    must(
                        must(icp(Target::Cloud(black_box(&cloud)), source, Isometry3::identity(), options).collect::<Result<Vec<_>, _>>().map_err(first_error))
                            .last()
                            .copied()
                            .ok_or("no ICP iteration"),
                    )
                },
                move |result: &Registration| {
                    assert_eq!(result.matched.get(), count, "all input points must register");
                    assert!(result.converged, "ICP failed to converge");
                    close(result.rms, 0.0, 1.0e-8);
                    close((result.pose.translation.vector - truth.translation.vector).norm(), 0.0, 1.0e-8);
                    close(result.pose.rotation.angle_to(&truth.rotation), 0.0, 1.0e-8);
                    digest([count as u64, 1])
                },
            )
        });
    }
    for (count, (regime, members)) in itertools::iproduct!([512_usize, 8_192], [("sparse", 2_usize), ("dense", 32)]) {
        runner.case(format!("proximity/broadphase/{regime}/{count}-boxes"), AllocationGate::Balanced, move || {
            let groups = count / members;
            let shape = SharedShape::cuboid(1.0, 1.0, 1.0);
            let boxes = (0..groups)
                .flat_map(|group| {
                    let shape = &shape;
                    (0..members).map(move |member| {
                        let x = nalgebra::convert::<usize, f64>(group) * 5.0;
                        let y = nalgebra::convert::<usize, f64>(member) * 0.01;
                        (Isometry3::translation(x, y, 0.0), shape.clone())
                    })
                })
                .collect::<Vec<_>>();
            let bvh = assembly(&boxes);
            let clearance = must(PositiveFinite::new(0.0));
            let expected = groups * members * (members - 1) / 2;
            (
                move || must(clashes(black_box(&bvh), None, clearance, |_, _| true).map_err(first_error)),
                move |pairs: &Vec<Clash>| {
                    assert_eq!(pairs.len(), expected, "analytic within-cluster pair total");
                    assert!(pairs.iter().all(|pair| pair.left < pair.right && pair.left / members == pair.right / members), "no intercluster or reversed pairs");
                    let mut found = pairs.iter().map(|pair| (pair.left, pair.right)).collect::<Vec<_>>();
                    found.sort_unstable();
                    let expected_pairs = (0..groups).flat_map(|group| (0..members).flat_map(move |left| (left + 1..members).map(move |right| (group * members + left, group * members + right))));
                    let hash = |pairs: &[(usize, usize)]| digest(pairs.iter().flat_map(|&(left, right)| [left as u64, right as u64]));
                    let actual = hash(&found);
                    must(rasm_bench::assert_digest(digest(expected_pairs.flat_map(|(left, right)| [left as u64, right as u64])), actual));
                    actual
                },
            )
        });
    }
}
