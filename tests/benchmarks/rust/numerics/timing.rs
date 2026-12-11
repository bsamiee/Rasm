use core::hint::black_box;

use criterion::{Criterion, Throughput};
use rasm_bench::must;

use crate::workloads::{Domain, visit};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(domain: Domain) {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let mut criterion = Criterion::default().configure_from_args();
    let mut group = criterion.benchmark_group(domain.name());
    group.sample_size(10);
    let Ok(()) = visit::<!>(
        |candidate| candidate == domain,
        |_, name, elements, _, mut case| {
            group.throughput(Throughput::Elements(elements));
            let mut verified = false;
            group.bench_function(name, |bencher| {
                if !verified {
                    _ = black_box(must(case.verify()));
                    verified = true;
                }
                bencher.iter(|| must(case.run()));
            });
            Ok(())
        },
    );
    group.finish();
    criterion.final_summary();
}
