use criterion::Criterion;
use itertools::Itertools as _;

use crate::{BenchError, Case, must, qos};

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn timing(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    qos::interactive(|| {
        let mut criterion = Criterion::default().configure_from_args();
        Case::distinct(cases)?
            .into_iter()
            .chunk_by(|case| case.id.operation)
            .into_iter()
            .try_for_each(|(operation, family)| {
                let family = family.collect::<Vec<_>>();
                let mut group = criterion.benchmark_group(operation);
                if let Some(measurement_time) = family.iter().filter_map(|case| case.measurement_time).max() {
                    group.measurement_time(measurement_time);
                }
                family.into_iter().try_for_each(|case| {
                    let mut prepared = None;
                    group.throughput(case.throughput.clone()).bench_function(case.id.parameter(), |bencher| must(prepared.get_or_insert_with(|| case.prepared()).as_mut()).workload.time(bencher));
                    prepared.transpose()?.map_or(Ok(()), |mut held| held.recheck())
                })
            })
            .map(|()| criterion.final_summary())
    })
}
