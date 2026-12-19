use core::num::NonZero;
use core::time::Duration;
use std::path::Path;
use std::process::Stdio;

use rasm_testing::process::isolated;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::process::{ChildStdout, Command};
use tokio::time::timeout;

use crate::errors::Failure;

// --- [CONSTANTS] -----------------------------------------------------------------------

const GRACE: Duration = Duration::from_millis(100);
const BOUND: Duration = Duration::from_secs(8);
const BUFFER: NonZero<usize> = NonZero::new(4096).unwrap();

// --- [OPERATIONS] ----------------------------------------------------------------------

fn peer(folder: &Path, mode: &str) -> Command {
    let mut command = isolated(env!("CARGO_BIN_EXE_proc-peer"), folder);
    command.arg(mode).stderr(Stdio::null());
    command
}

async fn ready_reader(stream: ChildStdout) -> Result<BufReader<ChildStdout>, Failure> {
    let mut reader = BufReader::new(stream);
    let mut started = String::new();
    timeout(BOUND, reader.read_line(&mut started)).await??;
    assert_eq!(started, "ready\n");
    Ok(reader)
}

#[cfg(any(target_vendor = "apple", target_os = "linux"))]
async fn pids(stream: ChildStdout) -> Result<[NonZero<u32>; 2], Failure> {
    let mut line = String::new();
    timeout(BOUND, BufReader::new(stream).read_line(&mut line)).await??;
    let fields = line.split_whitespace().next_chunk::<2>().map_err(|read| Failure::Pids { found: read.len() })?;
    Ok(fields.try_map(str::parse)?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[cfg(any(target_vendor = "apple", target_os = "linux"))]
mod groups;
mod io;
mod reap;
#[cfg(any(target_vendor = "apple", target_os = "linux", windows))]
mod watch;
