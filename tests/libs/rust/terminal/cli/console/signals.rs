use core::panic::Location;
use std::process::Stdio;

use nix::sys::signal::Signal;
use rasm_testing::process::signal;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::time::timeout;

use super::{LIMIT, command};
use crate::errors::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

#[tokio::test]
async fn broken_stdout_pipe_ends_successfully() -> Result<(), Failure> {
    let directory = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut child = command(directory.path(), &["--format", "jsonl", "rows", "--count", "32768"])?.stdout(Stdio::piped()).stderr(Stdio::null()).spawn()?;
    drop(child.stdout.take().ok_or(Location::caller())?);
    assert_eq!(timeout(LIMIT, child.wait()).await??.code(), Some(0));
    Ok(())
}

#[tokio::test]
async fn graceful_termination_after_first_record_exits_with_its_status() -> Result<(), Failure> {
    let directory = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut child = command(directory.path(), &["--format", "jsonl", "held"])?.stdout(Stdio::piped()).stderr(Stdio::null()).spawn()?;
    let mut lines = BufReader::new(child.stdout.take().ok_or(Location::caller())?).lines();
    assert_eq!(timeout(LIMIT, lines.next_line()).await??.as_deref(), Some("{\"id\":0,\"label\":\"oak\"}"));
    signal(child.id().ok_or(Location::caller())?, Signal::SIGTERM)?;
    assert_eq!(timeout(LIMIT, child.wait()).await??.code(), Some(143));
    assert_eq!(timeout(LIMIT, lines.next_line()).await??, None);
    Ok(())
}
