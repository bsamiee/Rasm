use core::fmt;
use core::hash::{Hash, Hasher as _};
use core::hint::black_box;
use core::num::TryFromIntError;
use std::io;
use std::path::PathBuf;
use std::process::ExitStatus;

use criterion::Throughput;
use nonempty_collections::NEVec;
use rasm_bench::{BenchError, assert_digest};
use xxhash_rust::xxh3::Xxh3;

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) type Outcome<T> = Result<T, Failure>;
pub(crate) type Prepare = Box<dyn FnOnce() -> Outcome<Prepared>>;
type Execution = dyn Fn(Validation) -> Outcome<u64>;

#[derive(Debug, Clone, Copy)]
pub(crate) enum Suite {
    Telemetry,
    Process,
    Cli,
}

impl Suite {
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Telemetry => "telemetry",
            Self::Process => "process",
            Self::Cli => "cli",
        }
    }

    fn cases(self, peer: &'static str) -> Vec<Case> {
        match self {
            Self::Telemetry => telemetry::cases(),
            Self::Process => process::cases(peer),
            Self::Cli => cli::cases(),
        }
    }
}

#[derive(Debug, Clone, Copy)]
enum Validation {
    Measure,
    Verify,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Regime {
    Easy,
    Hard,
}

#[derive(Clone, Copy, Debug)]
pub(crate) enum AllocationGate {
    Balanced,
    Zero,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Debug)]
struct Id {
    suite: Suite,
    name: &'static str,
    scale: &'static str,
    throughput: Throughput,
    allocation: AllocationGate,
}

impl Id {
    fn full(&self) -> String { format!("{}/{}/{}", self.suite.name(), self.name, self.scale) }
}

struct Case {
    id: Id,
    prepare: Prepare,
}

impl Case {
    fn new<F, O>(id: Id, setup: impl FnOnce() -> Outcome<(F, u64)> + 'static, run: impl Fn(&F) -> Outcome<O> + 'static, oracle: impl Fn(&O) -> Outcome<u64> + 'static) -> Self
    where
        F: 'static,
        O: 'static,
    {
        Self {
            id,
            prepare: Box::new(move || {
                let (fixture, expected) = setup()?;
                Ok(Prepared {
                    expected,
                    execute: Box::new(move |validation| {
                        let output = black_box(run(black_box(&fixture))?);
                        match validation {
                            Validation::Measure => Ok(0),
                            Validation::Verify => oracle(&output),
                        }
                    }),
                })
            }),
        }
    }
}

pub(crate) struct Prepared {
    expected: u64,
    execute: Box<Execution>,
}

impl Prepared {
    pub(crate) fn verify(&self) -> Outcome<u64> {
        let actual = (self.execute)(Validation::Verify)?;
        assert_digest(self.expected, actual)?;
        Ok(actual)
    }

    pub(crate) fn measure(&self) -> Outcome<()> { (self.execute)(Validation::Measure).map(drop) }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum Failure {
    #[error(transparent)]
    Bench(#[from] BenchError),
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Fmt(#[from] fmt::Error),
    #[error(transparent)]
    Int(#[from] TryFromIntError),
    #[error(transparent)]
    Clap(#[from] clap::Error),
    #[error("layered settings decode failed ({} total): {}", .0.len(), .0.first())]
    Settings(NEVec<rasm_cli::CommandError>),
    #[error(transparent)]
    Process(#[from] rasm_process::ProcessError),
    #[error(transparent)]
    Timeout(#[from] tokio::time::error::Elapsed),
    #[error(transparent)]
    Otel(#[from] opentelemetry_sdk::error::OTelSdkError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    JsonPath(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Proto(#[from] prost::DecodeError),
    #[error("benchmark fixture directory is not UTF-8: {}", .0.display())]
    NonUtf8Path(PathBuf),
    #[error("echo stream was not drained before reap")]
    EchoNotDrained,
    #[error("echo process did not exit successfully: {0}")]
    EchoExited(ExitStatus),
    #[error("structured JSON output lacks its final newline")]
    MissingTrailingNewline,
    #[error("OTLP batch lost its resource")]
    MissingResource,
    #[error("OTLP batch lost its instrumentation scope")]
    MissingInstrumentationScope,
    #[error("OTLP span lost sequence attribute")]
    MissingSequenceAttribute,
    #[error("OTLP span lost route attribute")]
    MissingRouteAttribute,
    #[error("OTLP span lacks ID or time, or lost recorded data")]
    InvalidSpanData,
    #[error("OTLP span event lost its byte count")]
    MissingEventByteCount,
    #[error("echo batch failed ({} total): {}", .0.len(), .0.first())]
    Batch(NEVec<Self>),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn fingerprint(value: &impl Hash) -> u64 {
    let mut hasher = Xxh3::new();
    value.hash(&mut hasher);
    hasher.finish()
}

pub(crate) fn visit(suite: Suite, peer: &'static str, mut run: impl FnMut(String, &'static str, &'static str, Throughput, AllocationGate, Prepare) -> Outcome<()>) -> Outcome<()> {
    for Case { id, prepare } in suite.cases(peer) {
        let full = id.full();
        run(full, id.name, id.scale, id.throughput, id.allocation, prepare)?;
    }
    Ok(())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cli;
mod process;
mod telemetry;
