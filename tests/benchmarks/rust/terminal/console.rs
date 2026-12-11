use core::hint::black_box;
use core::time::Duration;
use std::io::{self, Write as _};
use std::path::Path;
use std::process::ExitStatus;

use clap::ValueEnum as _;
use criterion::{BenchmarkId, Criterion, Throughput};
use rasm_bench::{assert_digest, must};
use tokio::process::Command;
use tokio::runtime::Builder;
use tokio::time::timeout;
use xxhash_rust::xxh3::xxh3_64;

use crate::corpus::Corpus;

// --- [CONSTANTS] -----------------------------------------------------------------------

const COUNTS: [usize; 2] = [4_096, 65_536];

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Timeout(#[from] tokio::time::error::Elapsed),
    #[error("console fixture exited with {status}: {stderr}")]
    Exit { status: ExitStatus, stderr: String },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn measured(directory: &Path, count: usize, corpus: &str) -> Result<Vec<u8>, Failure> {
    let output = timeout(
        Duration::from_secs(60),
        Command::new(env!("CARGO_BIN_EXE_terminal-console-fixture"))
            .env_clear()
            .current_dir(directory)
            .env("HOME", directory)
            .env("TMPDIR", directory)
            .args(["--log-target", "stderr", "--log-level", "off", "--sdk-disabled", "true", "--color", "never", "--paging", "never", "--format", "csv", "--corpus", corpus, "--count"])
            .arg(count.to_string())
            .kill_on_drop(true)
            .output(),
    )
    .await??;
    if output.status.success() { Ok(output.stdout) } else { Err(Failure::Exit { status: output.status, stderr: String::from_utf8_lossy(&output.stderr).into_owned() }) }
}

fn oracle(count: usize, corpus: Corpus) -> io::Result<u64> {
    let mut csv = b"id,label,dimension.height,dimension.unit\n".to_vec();
    let labels = match corpus {
        Corpus::Ascii => ["beam", "roof", "column", "slab"],
        Corpus::Unicode => ["梁", "سطح", "עמוד", "\"床,\"\"slab\"\"\""],
    };
    for index in 0..count {
        writeln!(csv, "{index},{},{},mm", labels[index % 4], 100 + index % 997)?;
    }
    Ok(xxh3_64(&csv))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod corpus;

fn main() {
    let runtime = must(Builder::new_current_thread().enable_all().build());
    let directory = must(tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")));
    let mut criterion = Criterion::default().configure_from_args();
    let mut group = criterion.benchmark_group("console/run-csv");
    group.sample_size(10);
    for (count, corpus) in COUNTS.into_iter().flat_map(|count| [Corpus::Ascii, Corpus::Unicode].map(move |corpus| (count, corpus))) {
        let expected = must(oracle(count, corpus));
        let argument = must(corpus.to_possible_value().ok_or_else(|| io::Error::other("benchmark corpus has no CLI spelling")));
        let measure = || runtime.block_on(measured(directory.path(), count, argument.get_name()));
        let mut ran = false;
        group.throughput(Throughput::Elements(count as u64));
        group.bench_function(BenchmarkId::new(argument.get_name(), count), |bencher| {
            if !ran {
                must(assert_digest(expected, xxh3_64(&must(measure()))));
                ran = true;
            }
            bencher.iter(|| black_box(must(measure())));
        });
        if ran {
            must(assert_digest(expected, xxh3_64(&must(measure()))));
        }
    }
    group.finish();
    criterion.final_summary();
}
