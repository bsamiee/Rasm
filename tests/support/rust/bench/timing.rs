use core::cell::LazyCell;

use criterion::Criterion;
use itertools::Itertools as _;
use validated::Validated;

use crate::{BenchError, Case, qos};

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn timing(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    qos::raise()?;
    let mut criterion = Criterion::default().configure_from_args();
    Case::distinct(cases)?
        .into_iter()
        .chunk_by(|case| case.id.operation)
        .into_iter()
        .flat_map(|(operation, family)| {
            let family = family.collect::<Vec<_>>();
            let mut group = criterion.benchmark_group(operation);
            family.iter().filter_map(|case| case.measurement_time).max().into_iter().for_each(|duration| {
                group.measurement_time(duration);
            });
            family
                .into_iter()
                .map(|case| {
                    let mut prepared = LazyCell::new(|| case.prepared());
                    group.throughput(case.throughput.clone()).bench_function(case.id.parameter(), |bencher| match LazyCell::force_mut(&mut prepared) {
                        Ok(held) => held.workload.time(bencher),
                        Err(_) => bencher.iter(|| ()),
                    });
                    LazyCell::into_inner(prepared).map_or(Ok(()), |outcome| outcome.and_then(|mut held| held.recheck()))
                })
                .collect::<Vec<_>>()
        })
        .collect::<Validated<(), _>>()
        .ok()
        .map(|()| criterion.final_summary())
        .map_err(BenchError::from)
}
