use core::iter;
use std::collections::BTreeMap;
use std::io;
use std::path::PathBuf;

use clap::Parser;
use criterion::measurement::{Measurement as _, WallTime};
use itertools::Itertools as _;
use serde::Serialize;
use validated::Validated;

use crate::errors::Fault;
#[cfg(target_os = "linux")]
use crate::perf::Counters;
#[cfg(target_os = "macos")]
use crate::rusage::Counters;
use crate::{BenchError, Case, Held, Id, Threads, qos};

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

impl Row {
    fn sampled<const N: usize>(name: String, case: Case, samples: usize, mut measure: impl FnMut(Id, &mut Held) -> Result<[(&'static str, u64); N], BenchError>) -> Result<Self, BenchError> {
        let threads = case.threads;
        let mut held = case.prepared()?;
        let series = iter::repeat_with(|| held.sample(&mut measure)).take(samples).process_results(|records| {
            let mut series = BTreeMap::<_, Vec<_>>::new();
            records.flatten().for_each(|(metric, value)| series.entry(metric).or_insert_with(|| Vec::with_capacity(samples)).push(value));
            series
        })?;
        held.recheck()?;
        Ok(Self { name, digest: format!("{:016x}", held.digest), threads, series })
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn smoke(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    sampled(cases, 1, |_, held| {
        let started = WallTime.start();
        held.call();
        Ok([("wall_ns", WallTime.end(started).as_nanos().strict_cast::<u64>())])
    })
}

pub fn counters(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    qos::raise()?;
    cfg_select! {
        any(target_os = "macos", target_os = "linux") => {
            let counters = &mut Counters::open()?;
            sampled(cases, 10, |id, held| counters.measure(id, || held.call()))
        }
        _ => {
            drop(cases);
            Err(Fault::CounterUnsupported.into())
        }
    }
}

fn sampled<const N: usize>(cases: impl IntoIterator<Item = Case>, samples: usize, mut measure: impl FnMut(Id, &mut Held) -> Result<[(&'static str, u64); N], BenchError>) -> Result<(), BenchError> {
    let options = Options::parse();
    let mut selected = Case::distinct(cases)?.into_iter().filter(|(name, _)| options.filter.as_deref().is_none_or(|filter| name.contains(filter))).peekable();
    match (selected.peek(), &options.filter) {
        (None, Some(filter)) => Err(BenchError::from(Fault::Unmatched { filter: filter.clone() })),
        _ => Ok(()),
    }?;
    let rows = selected.map(|(name, case)| Row::sampled(name, case, samples, &mut measure)).collect::<Validated<Vec<_>, _>>().ok()?;
    fs_err::write(&options.output, serde_json::to_vec(&rows).map_err(io::Error::from)?).map_err(BenchError::from)
}
