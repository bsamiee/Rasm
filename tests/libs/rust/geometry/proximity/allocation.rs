#![feature(integer_casts)]

use std::alloc::System;

use nalgebra::{Isometry3, Point3, Vector3};
use nonempty_collections::NEVec;
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use rasm_proximity::rays::{self, Hit, RayQuery};
use rasm_proximity::{Assembly, ProximityError};
use rasm_testing::{CountingAlloc, Reallocation, Tally};
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use rayon::{ThreadPoolBuildError, ThreadPoolBuilder};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn ray_batches_allocate_their_answers_and_one_stack_per_split() -> Result<Result<(), NEVec<ProximityError>>, ThreadPoolBuildError> {
    let workers = ThreadPoolBuilder::new().num_threads(2).build()?;
    drop(workers.broadcast(|_| ()));
    let measure = |count: u32| -> Result<(), NEVec<ProximityError>> {
        let side = count.isqrt();
        let at = |index: u32| (f64::from(index % side) * 3.0, f64::from(index / side % side) * 3.0);
        let cube = SharedShape::cuboid(1.0, 1.0, 1.0);
        let assembly = Assembly::new(BvhBuildStrategy::Binned, (0..side.pow(2)).map(at).map(|(x, y)| (Isometry3::translation(x, y, 0.0), cube.clone())))?;
        let probes = (0..count).map(at).map(|(x, y)| (Point3::new(x + 0.1, y + 0.1, 10.0), -Vector3::z_axis(), ..)).collect::<Vec<_>>();
        let rays = || probes.par_iter().copied();

        let max_allocations = 3 + count.next_power_of_two().ilog2().strict_cast::<usize>();
        let within = |query: &str, tally: Tally, answer: usize| {
            let max_bytes = count.strict_cast::<usize>() * (answer + size_of::<bool>()) + size_of::<[[usize; 3]; 63]>() + size_of::<usize>();
            assert!(tally.alloc_count <= max_allocations && tally.alloc_bytes <= max_bytes, "{query} allocated {} blocks of {} bytes over {count} rays", tally.alloc_count, tally.alloc_bytes);
        };

        drop(rays::query(&assembly, rays(), RayQuery::first)?);
        let (hits, hit_allocations) = ALLOCATOR.measure(|| rays::query(&assembly, rays(), RayQuery::first));
        drop(hits?);
        let (occlusion, occlusion_allocations) = ALLOCATOR.measure(|| rays::query(&assembly, rays(), RayQuery::occluded));
        drop(occlusion?);
        within("hits", hit_allocations, size_of::<Option<Hit>>());
        within("occlusion", occlusion_allocations, size_of::<bool>());
        Ok(())
    };
    Ok(workers.install(|| [1_000, 100_000].into_iter().try_for_each(measure)))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);
