use core::future::{pending, ready};
use core::time::Duration;
use std::process::Stdio;

use rasm_process::{grouped, reap};
use tempfile::TempDir;
#[cfg(unix)]
use tokio::io::AsyncReadExt as _;
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::time::timeout;

use crate::{BOUND, Failure, GRACE, Missing, peer};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test]
async fn normal_exit_and_reader_value_are_returned() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let child = grouped(peer(folder.path(), "clean"), GRACE)?;
    let (status, value) = timeout(BOUND, reap(child, GRACE, pending(), ready("finished"))).await??;
    assert_eq!((status.code(), value), (Some(17), Some("finished")));
    Ok(())
}

#[tokio::test]
async fn hung_reader_does_not_prevent_child_reaping() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let child = grouped(peer(folder.path(), "clean"), GRACE)?;
    let (status, value) = timeout(BOUND, reap(child, GRACE, pending(), pending::<()>())).await??;
    assert_eq!((status.code(), value), (Some(17), None));
    Ok(())
}

#[tokio::test]
async fn a_stop_with_remaining_time_allows_normal_exit() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = peer(folder.path(), "wait-input");
    command.stdin(Stdio::piped()).stdout(Stdio::piped());
    let mut child = grouped(command, GRACE)?;
    let mut reader = BufReader::new(child.stdout().take().ok_or(Failure::Missing(Missing::Stdout))?);
    let mut started = String::new();
    timeout(BOUND, reader.read_line(&mut started)).await??;
    assert_eq!(started, "ready\n");
    let mut writer = child.stdin().take().ok_or(Failure::Missing(Missing::Stdin))?;
    let stopping = tokio::sync::Notify::new();
    let requested = async {
        stopping.notify_one();
        Duration::from_secs(2)
    };
    let reading = async {
        stopping.notified().await;
        writer.write_all(&[29]).await
    };
    let (status, read) = timeout(BOUND, reap(child, GRACE, requested, reading)).await??;
    assert_eq!((status.code(), read.transpose()?), (Some(29), Some(())));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn stop_allows_term_handler_to_exit_with_its_own_status() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = peer(folder.path(), "term");
    command.stdout(Stdio::piped());
    let mut child = grouped(command, GRACE)?;
    let mut reader = BufReader::new(child.stdout().take().ok_or(Failure::Missing(Missing::Stdout))?);
    let mut started = String::new();
    timeout(BOUND, reader.read_line(&mut started)).await??;
    assert_eq!(started, "ready\n");
    let mut output = String::new();
    let (status, read) = timeout(BOUND, reap(child, Duration::from_secs(2), ready(Duration::ZERO), reader.read_to_string(&mut output))).await??;
    assert_eq!((status.code(), read.transpose()?, output.as_str()), (Some(42), Some(5), "TERM\n"));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn term_ignoring_child_is_killed_after_grace() -> Result<(), Failure> {
    use std::os::unix::process::ExitStatusExt as _;
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = peer(folder.path(), "ignore-term");
    command.stdout(Stdio::piped());
    let mut child = grouped(command, GRACE)?;
    let mut reader = BufReader::new(child.stdout().take().ok_or(Failure::Missing(Missing::Stdout))?);
    let mut started = String::new();
    timeout(BOUND, reader.read_line(&mut started)).await??;
    assert_eq!(started, "ready\n");
    let mut output = String::new();
    let (status, read) = timeout(BOUND, reap(child, Duration::from_secs(1), ready(Duration::ZERO), reader.read_to_string(&mut output))).await??;
    assert_eq!((status.signal(), read.transpose()?, output.as_str()), (Some(nix::libc::SIGKILL), Some(8), "ignored\n"));
    Ok(())
}
