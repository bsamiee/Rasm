#![feature(default_field_values, iterator_try_collect, nonpoison_mutex, sync_nonpoison)]

use std::io;

use camino::Utf8Path;
use opentelemetry_sdk::error::OTelSdkError;
use serde_json::Value;
use tempfile::TempDir;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    Utf8FixtureDirectory,
    Utf8LogName,
    Timestamp,
    LogTracer,
    ForwardedAttributes,
    ErrorLog,
    SourceChain,
    LoggerProvider,
    SuccessfulProviderShutdown,
    TimedOutProviders,
    PerSignalProviderTimeout,
    DurationHistogram,
    F64DurationHistogram,
    PositiveSize,
    PositiveCount,
    PositiveAge,
    RssMetric,
    RssSum,
    SelfRss,
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    ThreadMetric,
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    ThreadCountSum,
    DiskIoMetric,
    DiskIoCounter,
    CpuTimeMetric,
    CpuTimeCounter,
    ProcessUptime,
    UptimeGauge,
    LevelArgument,
    OtlpRequests,
    OtlpTraceRequest,
    OtlpLogRequest,
    ResourceLogs,
    CorrelatedLog,
    PossibleCompletionValues,
    FatalPanicRecord,
    PanicStacktrace,
    PanicSourceFile,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Sdk(#[from] OTelSdkError),
    #[error(transparent)]
    Hex(#[from] core::num::ParseIntError),
    #[error(transparent)]
    Json(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Trailing(#[from] serde_json::Error),
    #[error(transparent)]
    Clap(#[from] clap::Error),
    #[error(transparent)]
    Sysinfo(#[from] sysinfo::Error),
    #[error("missing {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn json(bytes: &[u8]) -> Result<Value, Failure> {
    let mut decoder = serde_json::Deserializer::from_slice(bytes);
    let value = serde_path_to_error::deserialize(&mut decoder)?;
    decoder.end()?;
    Ok(value)
}

fn directory() -> io::Result<TempDir> { tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")) }

fn utf8(folder: &TempDir) -> Result<&Utf8Path, Failure> { Utf8Path::from_path(folder.path()).ok_or(Failure::Missing(Missing::Utf8FixtureDirectory)) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod carrier;
mod export;
mod logs;
mod metrics;
mod process;
mod rotation;
