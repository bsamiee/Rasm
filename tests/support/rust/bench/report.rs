use core::array;
use std::collections::BTreeMap;
use std::io;
use std::path::PathBuf;

use clap::Parser;
use serde::Serialize;
use validated::Validated;

use crate::errors::Fault;
use crate::{BenchError, Case, Held, Id, Threads};

// --- [VALUES] --------------------------------------------------------------------------

const SAMPLES: usize = 10;

// --- [TYPES] ---------------------------------------------------------------------------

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
    series: BTreeMap<&'static str, [u64; SAMPLES]>,
}

impl Row {
    fn sampled<const N: usize>(name: String, case: Case, metrics: [&'static str; N], measure: &mut impl FnMut(Id, &mut Held) -> Result<[u64; N], BenchError>) -> Result<Self, BenchError> {
        let threads = case.threads;
        let mut held = case.prepared()?;
        let records: [_; SAMPLES] = array::try_from_fn(|_| held.sample(&mut *measure))?;
        held.recheck()?;
        let series = metrics.into_iter().enumerate().map(|(column, metric)| (metric, records.each_ref().map(|record| record[column]))).collect();
        Ok(Self { name, digest: format!("{:016x}", held.digest), threads, series })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn counters(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    cfg_select! {
        target_os = "macos" => crate::qos::raised(|| sampled(cases, crate::rusage::METRICS, |id, held| crate::rusage::measure(id, || held.call()))),
        target_os = "linux" => {
            let mut counters = crate::perf::Counters::open()?;
            sampled(cases, crate::perf::EVENTS.map(|(name, _)| name), |id, held| counters.measure(id, || held.call()))
        }
        _ => sampled(cases, [], |_, _| Err(Fault::CounterUnsupported.into())),
    }
}

fn sampled<const N: usize>(cases: impl IntoIterator<Item = Case>, metrics: [&'static str; N], mut measure: impl FnMut(Id, &mut Held) -> Result<[u64; N], BenchError>) -> Result<(), BenchError> {
    let Options { output, filter, .. } = Options::parse();
    let rows = Case::catalog(cases)?
        .into_iter()
        .filter(|(name, _)| filter.as_deref().is_none_or(|filter| name.contains(filter)))
        .map(|(name, case)| Row::sampled(name, case, metrics, &mut measure))
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    match (rows.is_empty(), filter) {
        (true, Some(filter)) => Err(Fault::Unmatched { filter }),
        _ => Ok(()),
    }?;

    let mut file = io::BufWriter::new(fs_err::File::create(output)?);
    serde_json::to_writer(&mut file, &rows).map_err(io::Error::from)?;
    io::Write::flush(&mut file).map_err(BenchError::from)
}
