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
use crate::{BenchError, Case, Held, Id, Threads};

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
    fn sampled<const N: usize>(
        name: String,
        case: Case,
        metrics: [&'static str; N],
        samples: usize,
        measure: &mut impl FnMut(Id, &mut Held) -> Result<[u64; N], BenchError>,
    ) -> Result<Self, BenchError> {
        let threads = case.threads;
        let mut held = case.prepared()?;
        let mut columns = metrics.map(|metric| (metric, Vec::with_capacity(samples)));
        iter::repeat_with(|| held.sample(&mut *measure)).take(samples).process_results(|records| {
            records.for_each(|record| iter::zip(&mut columns, record).for_each(|((_, column), value)| column.push(value)));
        })?;
        held.recheck()?;
        Ok(Self { name, digest: format!("{:016x}", held.digest), threads, series: columns.into_iter().collect() })
    }
}

pub fn smoke(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    sampled(cases, ["wall_ns"], 1, |_, held| {
        let started = WallTime.start();
        held.call();
        Ok([WallTime.end(started).as_nanos().strict_cast::<u64>()])
    })
}

pub fn counters(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    cfg_select! {
        target_os = "macos" => crate::qos::raised(|| sampled(cases, crate::rusage::METRICS, 10, |id, held| crate::rusage::measure(id, || held.call()))),
        target_os = "linux" => {
            let mut counters = crate::perf::Counters::open()?;
            sampled(cases, crate::perf::METRICS, 10, |id, held| counters.measure(id, || held.call()))
        }
        _ => {
            drop(cases);
            Err(Fault::CounterUnsupported.into())
        }
    }
}

fn sampled<const N: usize>(
    cases: impl IntoIterator<Item = Case>,
    metrics: [&'static str; N],
    samples: usize,
    mut measure: impl FnMut(Id, &mut Held) -> Result<[u64; N], BenchError>,
) -> Result<(), BenchError> {
    let Options { output, filter, .. } = Options::parse();
    let mut selected = Case::catalog(cases)?.into_iter().filter(|(name, _)| filter.as_deref().is_none_or(|filter| name.contains(filter))).peekable();
    match (selected.peek(), &filter) {
        (None, Some(filter)) => Err(BenchError::from(Fault::Unmatched { filter: filter.clone() })),
        _ => Ok(()),
    }?;
    let rows = selected.map(|(name, case)| Row::sampled(name, case, metrics, samples, &mut measure)).collect::<Validated<Vec<_>, _>>().ok()?;
    let mut file = io::BufWriter::new(fs_err::File::create(output)?);
    serde_json::to_writer(&mut file, &rows).map_err(io::Error::from)?;
    io::Write::flush(&mut file).map_err(BenchError::from)
}
