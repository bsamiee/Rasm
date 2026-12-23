use core::time::Duration;
use std::io;
use std::path::Path;

use rasm_testing::process::isolated;
use sysexits::ExitCode;
use tokio::process::Command;

use crate::errors::Failure;

// --- [MODULES] -------------------------------------------------------------------------

mod cells;
mod formats;
#[cfg(unix)]
mod signals;

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn stdout(args: &[&str], code: ExitCode) -> Result<Vec<u8>, Failure> {
    let directory = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR"))?;
    let output = tokio::time::timeout(LIMIT, command(directory.path(), args)?.output()).await??;
    assert_eq!(ExitCode::try_from(output.status), Ok(code), "{}", String::from_utf8_lossy(&output.stderr));
    Ok(output.stdout)
}

fn csv_records(bytes: &[u8]) -> Result<Vec<csv::StringRecord>, csv::Error> { csv::ReaderBuilder::new().has_headers(false).from_reader(bytes).into_records().collect() }

// --- [FIXTURES] ------------------------------------------------------------------------

const LIMIT: Duration = Duration::from_secs(15);

fn command(directory: &Path, args: &[&str]) -> io::Result<Command> {
    let mut command = isolated(env!("CARGO_BIN_EXE_console-fixture"), directory)?;
    command.args(["--color", "never", "--paging", "never", "--log-target", "stderr"]).args(args);
    Ok(command)
}
