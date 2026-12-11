use core::time::Duration;
use std::process::Stdio;

use nix::sys::signal::{Signal, kill};
use nix::unistd::Pid;
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::time::timeout;

use crate::{Failure, Missing, command};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test]
async fn broken_stdout_pipe_ends_successfully() -> Result<(), Failure> {
    let directory = tempfile::tempdir_in(env!("CARGO_MANIFEST_DIR"))?;
    let mut child = command(directory.path(), &["--format", "jsonl", "rows", "--count", "32768"]).stdout(Stdio::piped()).stderr(Stdio::null()).spawn()?;
    drop(child.stdout.take().ok_or(Failure::Missing(Missing::StdoutPipe))?);
    assert_eq!(timeout(Duration::from_secs(15), child.wait()).await??.code(), Some(0));
    Ok(())
}

#[tokio::test]
async fn graceful_termination_after_first_record_returns_temporary_failure() -> Result<(), Failure> {
    let directory = tempfile::tempdir_in(env!("CARGO_MANIFEST_DIR"))?;
    let mut child = command(directory.path(), &["--format", "jsonl", "held"]).stdout(Stdio::piped()).stderr(Stdio::null()).spawn()?;
    let mut lines = BufReader::new(child.stdout.take().ok_or(Failure::Missing(Missing::StdoutPipe))?).lines();
    assert_eq!(timeout(Duration::from_secs(15), lines.next_line()).await??.as_deref(), Some("{\"id\":0,\"label\":\"oak\"}"));
    let pid = child.id().and_then(|id| i32::try_from(id).ok()).ok_or(Failure::Missing(Missing::ChildPid))?;
    kill(Pid::from_raw(pid), Signal::SIGTERM)?;
    assert_eq!(timeout(Duration::from_secs(15), child.wait()).await??.code(), Some(75));
    assert_eq!(lines.next_line().await?, None);
    Ok(())
}
