use core::num::NonZero;
use core::time::Duration;
use std::io;
use std::path::Path;
use std::process::Stdio;

use rasm_processes::ProgramError;
use rasm_processes_tests::Mode;
use rasm_testing::process::isolated;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::process::{ChildStdout, Command};
use tokio::time::error::Elapsed;
use tokio::time::timeout;

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(any(target_vendor = "apple", target_os = "linux"))]
mod groups;
#[cfg(any(target_vendor = "apple", target_os = "linux", windows))]
mod lifetime;
mod reap;
mod streams;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
enum Failure {
    Io(io::Error),
    Timeout(Elapsed),
    Process(ProgramError),
    #[cfg(any(target_vendor = "apple", target_os = "linux"))]
    Pid(core::num::ParseIntError),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static core::panic::Location<'static>),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[cfg(any(target_vendor = "apple", target_os = "linux"))]
async fn pids(stream: ChildStdout) -> Result<[NonZero<u32>; 2], Failure> {
    let mut line = String::new();
    timeout(BOUND, BufReader::new(stream).read_line(&mut line)).await??;
    let (parent, leaf) = line.trim_end().split_once(' ').ok_or(core::panic::Location::caller())?;
    Ok([parent.parse()?, leaf.parse()?])
}

async fn ready_reader(stream: ChildStdout) -> Result<BufReader<ChildStdout>, Failure> {
    let mut reader = BufReader::new(stream);
    let mut started = String::new();
    timeout(BOUND, reader.read_line(&mut started)).await??;
    assert_eq!(started, "ready\n");
    Ok(reader)
}

// --- [FIXTURES] ------------------------------------------------------------------------

const BOUND: Duration = Duration::from_secs(8);
const BUFFER: NonZero<usize> = NonZero::new(4096).unwrap();
const GRACE: Duration = Duration::from_millis(100);

fn peer(folder: &Path, mode: Mode) -> io::Result<Command> {
    let mut command = mode.command(isolated(env!("CARGO_BIN_EXE_proc-peer"), folder)?)?;
    command.stderr(Stdio::null());
    Ok(command)
}
