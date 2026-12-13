use core::iter;
use std::collections::BTreeMap;
use std::io;
use std::path::PathBuf;

use clap::Parser;
use itertools::Itertools as _;
use serde::Serialize;
use serde_json::{Map, Value};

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
    series: BTreeMap<String, Vec<Value>>,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn sampled<S>(mut sample: impl FnMut(&Case, &mut Held) -> Result<S, BenchError>, cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError>
where S: Serialize {
    let options = Options::parse();
    let selected = Case::distinct(cases)?.into_iter().filter(|case| options.filter.as_deref().is_none_or(|filter| case.id.to_string().contains(filter))).collect::<Vec<_>>();
    match (selected.as_slice(), &options.filter) {
        ([], Some(filter)) => Err(BenchError::from(Fault::Unmatched { filter: filter.clone() })),
        _ => Ok(()),
    }?;
    let rows = selected
        .iter()
        .map(|case| -> Result<Row, BenchError> {
            let mut held = case.prepared()?;
            let samples = iter::repeat_n((), usize::from(options.samples))
                .map(|()| {
                    held.workload.stage();
                    sample(case, &mut held)
                })
                .process_results(|items| items.collect::<Vec<_>>())?;
            held.recheck()?;
            Ok(Row {
                name: case.id.to_string(),
                digest: format!("{:016x}", held.digest),
                threads: case.threads,
                series: samples
                    .iter()
                    .map(serde_json::to_value)
                    .process_results(|records| {
                        records
                            .flat_map(|record| match record {
                                Value::Object(fields) => fields,
                                _ => Map::new(),
                            })
                            .into_group_map()
                            .into_iter()
                            .collect()
                    })
                    .map_err(io::Error::from)?,
            })
        })
        .process_results(|items| items.collect::<Vec<_>>())?;
    Ok(fs_err::write(&options.output, serde_json::to_vec(&rows).map_err(io::Error::from)?)?)
}
