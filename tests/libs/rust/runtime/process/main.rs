#[cfg(any(target_vendor = "apple", target_os = "linux"))]
use core::num::NonZero;
use core::time::Duration;
use std::io::Error as IoError;
use std::path::Path;
use std::process::Stdio;

#[cfg(any(target_vendor = "apple", target_os = "linux"))]
use tokio::io::{AsyncBufReadExt as _, AsyncRead, BufReader};
use tokio::process::Command;

// --- [CONSTANTS] -----------------------------------------------------------------------

const GRACE: Duration = Duration::from_millis(100);
const BOUND: Duration = Duration::from_secs(8);

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] IoError),
    #[error(transparent)]
    Process(#[from] rasm_process::ProcessError),
    #[error(transparent)]
    Deadline(#[from] tokio::time::error::Elapsed),
    #[error(transparent)]
    Number(#[from] core::num::ParseIntError),
    #[error("peer omitted {0}")]
    Missing(&'static str),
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
    let mut fields = line.split_whitespace();
    let leader = fields.next().ok_or(Failure::Missing("leader PID"))?;
    let grandchild = fields.next().ok_or(Failure::Missing("grandchild PID"))?;
    Ok([leader.parse()?, grandchild.parse()?])
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[cfg(any(target_vendor = "apple", target_os = "linux"))]
mod groups;
mod io;
mod reap;
#[cfg(any(target_vendor = "apple", target_os = "linux", windows))]
mod watch;
