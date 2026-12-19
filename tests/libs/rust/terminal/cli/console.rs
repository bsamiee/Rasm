use core::time::Duration;
use std::path::Path;
use std::process::Output;

use rasm_testing::isolated;
use tokio::process::Command;

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn command(directory: &Path, args: &[&str]) -> Command {
    let mut command = isolated(env!("CARGO_BIN_EXE_console-fixture"), directory);
    command.args(["--color", "never", "--paging", "never", "--log-target", "stderr"]).args(args);
    command
}

async fn output(args: &[&str]) -> Result<Output, Failure> {
    let directory = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR"))?;
    Ok(tokio::time::timeout(Duration::from_secs(15), command(directory.path(), args).output()).await??)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cells;
mod formats;
#[cfg(unix)]
mod signals;
