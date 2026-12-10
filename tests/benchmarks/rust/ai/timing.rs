use core::cell::LazyCell;
use core::hint::black_box;
use std::io;
use std::path::Path;

use criterion::{Criterion, Throughput};
use rasm_bench::{assert_digest, must};

use crate::workloads::{Case, relay};

// --- [OPERATIONS] -----------------------------------------------------------------------

pub(crate) fn run(criterion: &mut Criterion, cases: impl Iterator<Item = Case>, echo_executable: &str, scratch: &Path) {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    for case in cases {
        let name = case.name();
        let (domain, id) = must(name.split_once('/').ok_or_else(|| io::Error::other("benchmark name has no domain")));
        let calls = match case {
            Case::Mcp { clients, .. } => clients,
            Case::Muxer { .. } => relay::CALLS,
            Case::Derang { calls } => calls,
        };
        let expected = LazyCell::new(|| {
            let expected = case.expected();
            must(assert_digest(expected, must(case.run(echo_executable, scratch))));
            expected
        });
        criterion.benchmark_group(domain).throughput(Throughput::Elements(must(u64::try_from(calls)))).bench_function(id, |bencher| {
            _ = *expected;
            bencher.iter(|| black_box(must(case.run(echo_executable, scratch))));
        });
    }
}
