use criterion::Criterion;
use itertools::Itertools as _;
use validated::Validated;

use crate::{BenchError, Case, qos};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn timing(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    qos::raised(|| {
        let mut criterion = Criterion::default().configure_from_args();
        Case::catalog(cases)?
            .into_iter()
            .map(|(_, case)| case)
            .chunk_by(|case| case.id.operation)
            .into_iter()
            .map(|(operation, family)| {
                let family = family.collect::<Vec<_>>();
                let mut group = criterion.benchmark_group(operation);
                family.iter().filter_map(|case| case.measurement_time).max().into_iter().for_each(|duration| {
                    group.measurement_time(duration);
                });
                family.into_iter().map(|case| case.time(&mut group)).collect::<Validated<(), _>>()
            })
            .collect::<Validated<(), _>>()
            .ok()
            .map(|()| criterion.final_summary())
            .map_err(BenchError::from)
    })
}
