use std::collections::BTreeSet;
use std::path::PathBuf;

use clap::Parser;
use dhat::HeapStats;
use serde::Serialize;

use crate::{AllocationDrift, AllocationStats, BenchError, CounterSample};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Serialize)]
pub struct NativeReport {
    name: String,
    digest: String,
    #[serde(flatten)]
    metrics: Metrics,
}

impl NativeReport {
    pub fn allocation(name: &str, digest: u64, samples: &[AllocationStats]) -> Result<Self, BenchError> {
        samples.iter().try_for_each(AllocationStats::require_no_retained)?;
        (!name.is_empty() && !samples.is_empty())
            .then(|| Self {
                name: name.to_owned(),
                digest: format!("{digest:016x}"),
                metrics: Metrics::Allocation {
                    alloc_count: samples.iter().map(|sample| sample.allocs).collect(),
                    alloc_bytes: samples.iter().map(|sample| sample.bytes_allocated).collect(),
                    peak_bytes: samples.iter().map(|sample| sample.peak_live_bytes).collect(),
                    curr_bytes: samples.iter().map(|sample| sample.live_bytes).collect(),
                    realloc_count: samples.iter().map(|sample| sample.reallocs).collect(),
                },
            })
            .ok_or(BenchError::EmptyReport)
    }

    pub fn heap(name: &str, digest: u64, samples: &[HeapStats]) -> Result<Self, BenchError> {
        samples.iter().try_for_each(|sample| (sample.curr_bytes == 0).then_some(()).ok_or(BenchError::AllocationDrift { kind: AllocationDrift::Retained, bytes: sample.curr_bytes }))?;
        (!name.is_empty() && !samples.is_empty())
            .then(|| Self {
                name: name.to_owned(),
                digest: format!("{digest:016x}"),
                metrics: Metrics::Heap {
                    alloc_count: samples.iter().map(|sample| sample.total_blocks).collect(),
                    alloc_bytes: samples.iter().map(|sample| sample.total_bytes).collect(),
                    peak_bytes: samples.iter().map(|sample| sample.max_bytes).collect(),
                    curr_bytes: samples.iter().map(|sample| sample.curr_bytes).collect(),
                },
            })
            .ok_or(BenchError::EmptyReport)
    }

    pub fn counters(name: &str, digest: u64, samples: &[CounterSample]) -> Result<Self, BenchError> {
        (!name.is_empty() && !samples.is_empty())
            .then(|| Self {
                name: name.to_owned(),
                digest: format!("{digest:016x}"),
                metrics: Metrics::Counters {
                    instructions: samples.iter().map(|sample| sample.instructions.get()).collect(),
                    cycles: samples.iter().map(|sample| sample.cycles.get()).collect(),
                    phys_footprint: samples.iter().map(|sample| sample.phys_footprint).collect(),
                    resident_size: samples.iter().map(|sample| sample.resident_size).collect(),
                },
            })
            .ok_or(BenchError::EmptyReport)
    }
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
enum Metrics {
    Allocation { alloc_count: Vec<usize>, alloc_bytes: Vec<usize>, peak_bytes: Vec<usize>, curr_bytes: Vec<usize>, realloc_count: Vec<usize> },
    Heap { alloc_count: Vec<u64>, alloc_bytes: Vec<u64>, peak_bytes: Vec<usize>, curr_bytes: Vec<usize> },
    Counters { instructions: Vec<u64>, cycles: Vec<u64>, phys_footprint: Vec<u64>, resident_size: Vec<u64> },
}

#[derive(Debug, Parser)]
pub struct NativeOptions {
    #[arg(long, env = "RASM_BENCH_OUTPUT")]
    output: PathBuf,
    filter: Option<String>,
    #[arg(long = "bench", hide = true)]
    _bench: bool,
}

impl NativeOptions {
    #[must_use]
    pub fn matches(&self, name: &str) -> bool { self.filter.as_deref().is_none_or(|filter| name.contains(filter)) }

    pub fn write(&self, reports: &[NativeReport]) -> Result<(), BenchError> {
        let first = reports.first().ok_or(BenchError::EmptyReport)?;
        let profile = core::mem::discriminant(&first.metrics);
        (reports.iter().map(|report| &report.name).collect::<BTreeSet<_>>().len() == reports.len() && reports.iter().all(|report| core::mem::discriminant(&report.metrics) == profile))
            .then_some(())
            .ok_or(BenchError::InvalidReport)?;
        serde_json::to_writer(fs_err::File::create(&self.output)?, reports)?;
        Ok(())
    }
}
