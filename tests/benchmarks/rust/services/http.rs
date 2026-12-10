use core::cell::LazyCell;
use core::hint::black_box;
use core::time::Duration;

use criterion::{Criterion, Throughput, criterion_group, criterion_main};
use rasm_bench::must;
use rasm_bench_services::{Fixture, GROUP, cases};

// --- [COMPOSITION] ---------------------------------------------------------------------

fn bench(criterion: &mut Criterion) {
    let mut group = criterion.benchmark_group(GROUP);
    group.sample_size(20).warm_up_time(Duration::from_secs(1)).measurement_time(Duration::from_secs(2));
    for case in cases() {
        let fixture = LazyCell::new(|| {
            let fixture = Fixture::new(case);
            must(fixture.run());
            fixture
        });
        group.throughput(Throughput::Bytes(case.transfer_bytes()));
        group.bench_function(case.id(), |bencher| {
            let fixture = &*fixture;
            bencher.iter(|| black_box(must(black_box(fixture).run())));
        });
    }
    group.finish();
}

criterion_group!(benches, bench);
criterion_main!(benches);
