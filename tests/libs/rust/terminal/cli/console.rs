use core::time::Duration;
use std::path::Path;

use rasm_testing::process::isolated;
use tokio::process::Command;

use crate::errors::Failure;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIMIT: Duration = Duration::from_secs(15);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn command(directory: &Path, args: &[&str]) -> Command {
    let mut command = isolated(env!("CARGO_BIN_EXE_console-fixture"), directory);
    command.args(["--color", "never", "--paging", "never", "--log-target", "stderr"]).args(args);
    command
}

async fn stdout(args: &[&str], code: i32) -> Result<Vec<u8>, Failure> {
    let directory = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR"))?;
    let output = tokio::time::timeout(LIMIT, command(directory.path(), args).output()).await??;
    assert_eq!(output.status.code(), Some(code), "{}", String::from_utf8_lossy(&output.stderr));
    Ok(output.stdout)
}

fn csv_records(bytes: &[u8]) -> Result<Vec<csv::StringRecord>, csv::Error> { csv::ReaderBuilder::new().has_headers(false).from_reader(bytes).into_records().collect() }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cells;
mod formats;
#[cfg(unix)]
mod signals;
