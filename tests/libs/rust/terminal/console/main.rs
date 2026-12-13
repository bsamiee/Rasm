#![feature(iterator_try_collect)]

use core::time::Duration;
use std::path::Path;
use std::process::Output;

use rasm_testing::isolated;
use serde::de::DeserializeOwned;
use tokio::process::Command;

// --- [TYPES] ---------------------------------------------------------------------------

#[cfg(unix)]
#[derive(Debug, Clone, Copy)]
enum Missing {
    StdoutPipe,
    ChildPid,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    JsonPath(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Csv(#[from] csv::Error),
    #[error(transparent)]
    Utf8(#[from] core::str::Utf8Error),
    #[cfg(unix)]
    #[error("missing {0:?}")]
    Missing(Missing),
    #[cfg(unix)]
    #[error(transparent)]
    Signal(#[from] nix::errno::Errno),
    #[error(transparent)]
    Timeout(#[from] tokio::time::error::Elapsed),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn command(directory: &Path, args: &[&str]) -> Command {
    let mut command = isolated(env!("CARGO_BIN_EXE_console-fixture"), directory);
    command.args(["--color", "never", "--paging", "never", "--log-target", "stderr"]).args(args);
    command
}

async fn output(args: &[&str]) -> Result<Output, Failure> {
    let directory = tempfile::tempdir_in(env!("CARGO_MANIFEST_DIR"))?;
    Ok(tokio::time::timeout(Duration::from_secs(15), command(directory.path(), args).output()).await??)
}

fn decoded<T>(bytes: &[u8]) -> Result<T, Failure>
where T: DeserializeOwned {
    let mut reader = serde_json::Deserializer::from_slice(bytes);
    let value = serde_path_to_error::deserialize(&mut reader)?;
    reader.end()?;
    Ok(value)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cells;
mod formats;
#[cfg(unix)]
mod signals;
