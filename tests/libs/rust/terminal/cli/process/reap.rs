use core::future::{pending, ready};
use core::panic::Location;
use core::time::Duration;
use std::process::Stdio;

use futures::future::Either;
use rasm_cli::process::Group;
use rasm_cli_tests::peer::Mode;
use rstest::rstest;
use tempfile::TempDir;
#[cfg(unix)]
use tokio::io::AsyncReadExt as _;
use tokio::io::AsyncWriteExt as _;
use tokio::time::timeout;

use super::{BOUND, GRACE, peer, ready_reader};
use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::completed_reader(Some("finished"))]
#[case::hung_reader(None)]
#[tokio::test]
async fn normal_exit_reaps_even_when_the_reader_hangs(#[case] expected: Option<&str>) -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let child = Group::spawn(peer(folder.path(), Mode::Clean)?, GRACE)?;
    let reader = match expected {
        Some(value) => Either::Left(ready(value)),
        None => Either::Right(pending()),
    };
    let (status, value) = timeout(BOUND, child.reap(GRACE, pending(), reader)).await??;
    assert_eq!((status.code(), value), (Some(17), expected));
    Ok(())
}

#[tokio::test]
async fn a_stop_with_remaining_time_allows_normal_exit() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = peer(folder.path(), Mode::WaitInput)?;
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
#[case::term_handler(Mode::Term, Duration::from_secs(2), Some(42), None, "TERM\n")]
#[case::term_ignoring_child(Mode::IgnoreTerm, Duration::from_secs(1), None, Some(nix::libc::SIGKILL), "ignored\n")]
#[tokio::test]
async fn stop_lets_term_handler_finish_or_kills_after_grace(
    #[case] mode: Mode,
    #[case] grace: Duration,
    #[case] code: Option<i32>,
    #[case] signal: Option<i32>,
    #[case] expected: &str,
) -> Result<(), Failure> {
    use std::os::unix::process::ExitStatusExt as _;
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = peer(folder.path(), mode)?;
    command.stdout(Stdio::piped());
    let mut child = Group::spawn(command, GRACE)?;
    let mut reader = ready_reader(child.stdout().take().ok_or(Location::caller())?).await?;
    let mut output = String::new();
    let (status, read) = timeout(BOUND, child.reap(grace, ready(Duration::ZERO), reader.read_to_string(&mut output))).await??;
    assert_eq!((status.code(), status.signal(), read.transpose()?, output.as_str()), (code, signal, Some(expected.len()), expected));
    Ok(())
}
