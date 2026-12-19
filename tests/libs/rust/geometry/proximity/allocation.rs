#![feature(integer_casts)]

use std::alloc::System;

use nalgebra::{Isometry3, Point3, Vector3};
use nonempty_collections::NEVec;
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use rasm_proximity::rays::{self, Hit};
use rasm_proximity::{Assembly, ProximityError};
use rasm_testing::{CountingAlloc, Reallocation, Tally};
use rayon::ThreadPoolBuilder;
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn ray_batches_allocate_their_answers_and_one_stack_per_split() -> Result<(), Box<dyn core::error::Error>> {
    let workers = ThreadPoolBuilder::new().num_threads(2).build()?;
    drop(workers.broadcast(|_| ()));
    let measure = |count: u32| -> Result<(), NEVec<ProximityError>> {
        let side = count.isqrt();
        let at = |index: u32| (f64::from(index % side) * 3.0, f64::from(index / side % side) * 3.0);
        let assembly = Assembly::new(BvhBuildStrategy::Binned, (0..side.pow(2)).map(at).map(|(x, y)| (Isometry3::translation(x, y, 0.0), SharedShape::cuboid(1.0, 1.0, 1.0))))?;
        let probes = (0..count).map(at).map(|(x, y)| (Point3::new(x + 0.1, y + 0.1, 10.0), -Vector3::z_axis(), ..)).collect::<Vec<_>>();
        let within = |tally: Tally, answer: usize| {
            tally.alloc_count <= 3 + count.next_power_of_two().ilog2().strict_cast::<usize>()
                && tally.alloc_bytes <= count.strict_cast::<usize>() * (answer + size_of::<bool>()) + size_of::<[[usize; 3]; 63]>() + size_of::<usize>()
        };
        drop(rays::hits(&assembly, probes.par_iter().copied())?);
        let (hits, hit_allocations) = ALLOCATOR.measure(|| rays::hits(&assembly, probes.par_iter().copied()).map(drop));
        hits?;
        let (occlusion, occluded) = ALLOCATOR.measure(|| rays::occluded(&assembly, probes.par_iter().copied()).map(drop));
        occlusion?;
        assert!(within(hit_allocations, size_of::<Option<Hit>>()), "hits allocated {} blocks of {} bytes over {count} rays", hit_allocations.alloc_count, hit_allocations.alloc_bytes);
        assert!(within(occluded, size_of::<bool>()), "occlusion allocated {} blocks of {} bytes over {count} rays", occluded.alloc_count, occluded.alloc_bytes);
        Ok(())
    };
    workers.install(|| [1_000, 100_000].into_iter().try_for_each(measure)).map_err(|errors| format!("ray batch: {errors:?}").into())
}
