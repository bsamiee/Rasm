use core::iter;
use std::collections::BTreeMap;
use std::io;
use std::path::PathBuf;

use clap::Parser;
use serde::Serialize;
use validated::Validated;

use crate::error::Fault;
use crate::{BenchError, Case, Held, Id, Threads};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
struct Options {
    #[arg(long)]
    output: PathBuf,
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
    series: BTreeMap<&'static str, Vec<u64>>,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn sampled<S>(samples: usize, mut measure: impl FnMut(Id, &mut Held) -> Result<S, BenchError>, cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError>
where S: IntoIterator<Item = (&'static str, u64)> {
    let options = Options::parse();
    let mut selected = Case::distinct(cases)?.into_iter().filter(|(name, _)| options.filter.as_deref().is_none_or(|filter| name.contains(filter))).peekable();
    match (selected.peek(), &options.filter) {
        (None, Some(filter)) => Err(BenchError::from(Fault::Unmatched { filter: filter.clone() })),
        _ => Ok(()),
    }?;
    let rows = selected
        .map(|(name, case)| -> Result<Row, BenchError> {
            let mut held = case.prepared()?;
            let records = iter::repeat_n((), samples).map(|()| held.sample(&mut measure)).collect::<Result<Vec<_>, _>>()?;
            held.recheck()?;
            let mut series = BTreeMap::<_, Vec<_>>::new();
            records.into_iter().flatten().for_each(|(metric, value)| series.entry(metric).or_insert_with(|| Vec::with_capacity(samples)).push(value));
            Ok(Row { name, digest: format!("{:016x}", held.digest), threads: case.threads, series })
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    Ok(fs_err::write(&options.output, serde_json::to_vec(&rows).map_err(io::Error::from)?)?)
}
