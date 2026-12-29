use core::num::NonZero;
use core::time::Duration;
use std::io;
use std::process::Stdio;

use rasm_processes::ProgramError;
use rasm_processes_tests::Mode;
use rasm_testing::process::isolated;
use tempfile::TempDir;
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

async fn greeting(stream: Option<ChildStdout>) -> Result<(String, BufReader<ChildStdout>), Failure> {
    let mut reader = BufReader::new(stream.ok_or(core::panic::Location::caller())?);
    let mut line = String::new();
    timeout(BOUND, reader.read_line(&mut line)).await??;
    Ok((line, reader))
}

async fn ready_reader(stream: Option<ChildStdout>) -> Result<BufReader<ChildStdout>, Failure> {
    let (started, reader) = greeting(stream).await?;
    assert_eq!(started, "ready\n");
    Ok(reader)
}

// --- [FIXTURES] ------------------------------------------------------------------------

const BOUND: Duration = Duration::from_secs(8);
const BUFFER: NonZero<usize> = NonZero::new(4096).unwrap();
const GRACE: Duration = Duration::from_millis(100);

fn peer(mode: Mode) -> io::Result<(TempDir, Command)> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = mode.command(isolated(env!("CARGO_BIN_EXE_proc-peer"), folder.path())?)?;
    command.stderr(Stdio::null());
    Ok((folder, command))
}
