use core::cell::LazyCell;
use core::hint::black_box;
use core::time::Duration;

use criterion::{Criterion, Throughput, criterion_group, criterion_main};
use rasm_bench::must;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn bench(criterion: &mut Criterion) {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let mut group = criterion.benchmark_group(workloads::GROUP);
    group.sample_size(20).warm_up_time(Duration::from_secs(1)).measurement_time(Duration::from_secs(2));
    for case in workloads::cases() {
        let fixture = LazyCell::new(|| {
            let fixture = workloads::Fixture::new(case);
            must(fixture.run());
            fixture
        });
        let transfer_bytes = 2 * u64::from(case.clients) * u64::from(workloads::STREAMS) * u64::from(case.payload_kib) * 1024;
        group.throughput(Throughput::Bytes(transfer_bytes));
        group.bench_function(case.id(), |bencher| {
            let fixture = &*fixture;
            bencher.iter(|| black_box(must(black_box(fixture).run())));
        });
    }
    group.finish();
}

criterion_group!(benches, bench);
criterion_main!(benches);
