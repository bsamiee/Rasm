use tango_bench::{Benchmark, benchmark_fn};

use crate::{Case, Pairing, must, qos};

// --- [COMPOSITION] ---------------------------------------------------------------------

#[track_caller]
#[must_use]
pub fn paired(cases: impl IntoIterator<Item = Case>) -> Vec<Benchmark> {
    must(qos::raise().and_then(|()| Case::distinct(cases)))
        .into_iter()
        .filter(|case| case.pairing == Pairing::Concurrent)
        .map(|case| {
            benchmark_fn(case.id.to_string(), move |bencher| {
                let mut held = must(case.prepared());
                bencher.iter(move || held.call())
            })
        })
        .collect()
}
