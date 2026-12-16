use core::iter;
use std::collections::BTreeMap;
use std::io;
use std::path::PathBuf;

use clap::Parser;
use itertools::Itertools as _;
use serde::Serialize;
use serde_json::Number;
use validated::Validated;

use crate::error::Fault;
use crate::{BenchError, Case, Held, Threads};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
struct Options {
    #[arg(long, env = "RASM_BENCH_OUTPUT")]
    output: PathBuf,
    #[arg(long, env = "RASM_BENCH_SAMPLES", default_value_t = 10, value_parser = clap::value_parser!(u16).range(1..))]
    samples: u16,
    filter: Option<String>,
    #[arg(long = "bench", hide = true)]
    _bench: bool,
}

#[derive(Debug, Serialize)]
struct Row {
    name: String,
    digest: String,
    threads: Threads,
    #[serde(flatten)]
    series: BTreeMap<String, Vec<Number>>,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn sampled<S>(mut measure: impl FnMut(&Case, &mut Held) -> Result<S, BenchError>, cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError>
where S: Serialize {
    let options = Options::parse();
    let selected =
        Case::distinct(cases)?.into_iter().map(|case| (case.id.to_string(), case)).filter(|(name, _)| options.filter.as_deref().is_none_or(|filter| name.contains(filter))).collect::<Vec<_>>();
    match (selected.as_slice(), &options.filter) {
        ([], Some(filter)) => Err(BenchError::from(Fault::Unmatched { filter: filter.clone() })),
        _ => Ok(()),
    }?;
    let rows = selected
        .into_iter()
        .map(|(name, case)| -> Result<Row, BenchError> {
            let mut held = case.prepared()?;
            let samples = iter::repeat_n((), usize::from(options.samples))
                .map(|()| {
                    held.workload.stage();
                    measure(&case, &mut held)
                })
                .process_results(|items| items.collect::<Vec<_>>())?;
            held.recheck()?;
            Ok(Row {
                name,
                digest: format!("{:016x}", held.digest),
                threads: case.threads,
                series: samples
                    .iter()
                    .map(|sample| serde_path_to_error::serialize(sample, serde_json::value::Serializer).and_then(serde_path_to_error::deserialize::<_, BTreeMap<String, Number>>))
                    .process_results(|records| records.flatten().into_group_map().into_iter().collect())
                    .map_err(|source| Fault::Sample { id: case.id, source })?,
            })
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    Ok(fs_err::write(&options.output, serde_json::to_vec(&rows).map_err(io::Error::from)?)?)
}
