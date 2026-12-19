use core::cell::LazyCell;

use criterion::{Bencher, BenchmarkId, Criterion};
use itertools::Itertools as _;
use validated::Validated;

use crate::{BenchError, Case, Held, qos};

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn timing(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    qos::raise()?;
    let mut criterion = Criterion::default().configure_from_args();
    let time = |bencher: &mut Bencher<'_>, prepared: &mut Result<Held, BenchError>| match prepared {
        Ok(held) => held.workload.time(bencher),
        Err(_) => bencher.iter(|| ()),
    };
    Case::distinct(cases)?
        .into_iter()
        .map(|(_, case)| case)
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
                    group.throughput(case.throughput.clone()).bench_function(BenchmarkId::new(case.id.regime, case.id.size), |bencher| time(bencher, LazyCell::force_mut(&mut prepared)));
                    LazyCell::into_inner(prepared).ok().transpose().and_then(|mut held| held.as_mut().map_or(Ok(()), Held::recheck))
                })
                .collect::<Vec<_>>()
        })
        .collect::<Validated<(), _>>()
        .ok()
        .map(|()| criterion.final_summary())
        .map_err(BenchError::from)
}
