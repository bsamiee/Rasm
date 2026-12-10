#![feature(nonpoison_condvar, nonpoison_mutex, sync_nonpoison)]

use std::io;

use camino::Utf8Path;
use opentelemetry_sdk::error::OTelSdkError;
use serde_json::Value;
use tempfile::TempDir;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Sdk(#[from] OTelSdkError),
    #[error(transparent)]
    Json(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Trailing(#[from] serde_json::Error),
    #[error(transparent)]
    Clap(#[from] clap::Error),
    #[error(transparent)]
    Sysinfo(#[from] sysinfo::Error),
    #[error("missing {0}")]
    Missing(&'static str),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn json(bytes: &[u8]) -> Result<Value, Failure> {
    let mut decoder = serde_json::Deserializer::from_slice(bytes);
    let value = serde_path_to_error::deserialize(&mut decoder)?;
    decoder.end()?;
    Ok(value)
}

fn directory() -> io::Result<TempDir> { tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")) }

fn utf8(folder: &TempDir) -> Result<&Utf8Path, Failure> { Utf8Path::from_path(folder.path()).ok_or(Failure::Missing("UTF-8 fixture directory")) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod carrier;
mod export;
mod logs;
mod metrics;
mod process;
mod rotation;
