use core::future::{pending, ready};
use core::panic::Location;
use core::time::Duration;
use std::process::Stdio;

use rasm_cli::process::Group;
#[cfg(unix)]
use rstest::rstest;
use tempfile::TempDir;
#[cfg(unix)]
use tokio::io::AsyncReadExt as _;
use tokio::io::AsyncWriteExt as _;
use tokio::time::timeout;

use super::{BOUND, GRACE, peer, ready_reader};
use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test]
async fn normal_exit_and_reader_value_are_returned() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let child = Group::spawn(peer(folder.path(), "clean"), GRACE)?;
    let (status, value) = timeout(BOUND, child.reap(GRACE, pending(), ready("finished"))).await??;
    assert_eq!((status.code(), value), (Some(17), Some("finished")));
    Ok(())
}

#[tokio::test]
async fn hung_reader_does_not_prevent_child_reaping() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let child = Group::spawn(peer(folder.path(), "clean"), GRACE)?;
    let (status, value) = timeout(BOUND, child.reap(GRACE, pending(), pending::<()>())).await??;
    assert_eq!((status.code(), value), (Some(17), None));
    Ok(())
}

#[tokio::test]
async fn a_stop_with_remaining_time_allows_normal_exit() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = peer(folder.path(), "wait-input");
    command.stdin(Stdio::piped()).stdout(Stdio::piped());
    let mut child = Group::spawn(command, GRACE)?;
    let _reader = ready_reader(child.stdout().take().ok_or(Location::caller())?).await?;
    let mut writer = child.stdin().take().ok_or(Location::caller())?;
    let stopping = tokio::sync::Notify::new();
    let requested = async {
        stopping.notify_one();
        Duration::from_secs(2)
    };
    let reading = async {
        stopping.notified().await;
        writer.write_all(&[29]).await
    };
    let (status, read) = timeout(BOUND, child.reap(GRACE, requested, reading)).await??;
    assert_eq!((status.code(), read.transpose()?), (Some(29), Some(())));
    Ok(())
}

#[cfg(unix)]
#[rstest]
#[case::term_handler("term", Duration::from_secs(2), Some(42), None, "TERM\n")]
#[case::term_ignoring_child("ignore-term", Duration::from_secs(1), None, Some(nix::libc::SIGKILL), "ignored\n")]
#[tokio::test]
async fn stop_lets_term_handler_finish_or_kills_after_grace(
    #[case] mode: &str,
    #[case] grace: Duration,
    #[case] code: Option<i32>,
    #[case] signal: Option<i32>,
    #[case] expected: &str,
) -> Result<(), Failure> {
    use std::os::unix::process::ExitStatusExt as _;
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = peer(folder.path(), mode);
    command.stdout(Stdio::piped());
    let mut child = Group::spawn(command, GRACE)?;
    let mut reader = ready_reader(child.stdout().take().ok_or(Location::caller())?).await?;
    let mut output = String::new();
    let (status, read) = timeout(BOUND, child.reap(grace, ready(Duration::ZERO), reader.read_to_string(&mut output))).await??;
    assert_eq!((status.code(), status.signal(), read.transpose()?, output.as_str()), (code, signal, Some(expected.len()), expected));
    Ok(())
}
