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
        .map(|(_, case)| case)
        .chunk_by(|case| case.id.operation)
        .into_iter()
        .flat_map(|(operation, family)| {
            let family = family.collect::<Vec<_>>();
            let mut group = criterion.benchmark_group(operation);
            family.iter().filter_map(|case| case.measurement_time).max().into_iter().for_each(|duration| {
                group.measurement_time(duration);
            });
            family.into_iter().map(|case| case.time(&mut group)).collect::<Vec<_>>()
        })
        .collect::<Validated<(), _>>()
        .ok()
        .map(|()| criterion.final_summary())
        .map_err(BenchError::from)
}
