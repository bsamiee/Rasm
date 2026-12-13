#![cfg_attr(any(target_vendor = "apple", target_os = "linux"), feature(array_try_map, iter_next_chunk))]

use core::num::NonZero;
use core::time::Duration;
use std::io::Error;
use std::path::Path;
use std::process::Stdio;

#[cfg(any(target_vendor = "apple", target_os = "linux"))]
use tokio::io::{AsyncBufReadExt as _, AsyncRead, BufReader};
use tokio::process::Command;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    #[cfg(any(target_vendor = "apple", target_os = "linux"))]
    LeaderPid,
    #[cfg(any(target_vendor = "apple", target_os = "linux"))]
    GrandchildPid,
    Pid,
    #[cfg(any(target_vendor = "apple", target_os = "linux"))]
    OwnerPid,
    Stdout,
    Stdin,
    #[cfg(unix)]
    User,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const GRACE: Duration = Duration::from_millis(100);
const BOUND: Duration = Duration::from_secs(8);
const BUFFER: NonZero<usize> = NonZero::new(4096).unwrap();

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] Error),
    #[error(transparent)]
    Process(#[from] rasm_process::ProcessError),
    #[error(transparent)]
    Deadline(#[from] tokio::time::error::Elapsed),
    #[error(transparent)]
    Number(#[from] core::num::ParseIntError),
    #[error("peer omitted {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn peer(folder: &Path, mode: &str) -> Command {
    let mut command = rasm_testing::isolated(env!("CARGO_BIN_EXE_proc-peer"), folder);
    command.arg(mode).stderr(Stdio::null());
    command
}

#[cfg(any(target_vendor = "apple", target_os = "linux"))]
async fn pids(stream: impl AsyncRead + Unpin) -> Result<[NonZero<u32>; 2], Failure> {
    let mut line = String::new();
    tokio::time::timeout(BOUND, BufReader::new(stream).read_line(&mut line)).await??;
    let fields = line.split_whitespace().next_chunk::<2>().map_err(|read| {
        Failure::Missing(match read.as_slice() {
            [] => Missing::LeaderPid,
            [_, ..] => Missing::GrandchildPid,
        })
    })?;
    Ok(fields.try_map(str::parse)?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[cfg(any(target_vendor = "apple", target_os = "linux"))]
mod groups;
mod io;
mod reap;
#[cfg(any(target_vendor = "apple", target_os = "linux", windows))]
mod watch;
