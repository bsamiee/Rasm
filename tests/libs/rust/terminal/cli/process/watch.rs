use core::future::poll_fn;
use core::num::NonZero;
use core::panic::Location;
use core::pin::pin;
use core::task::Poll;
#[cfg(unix)]
use std::ffi::{OsStr, OsString};
#[cfg(unix)]
use std::io;
#[cfg(unix)]
use std::path::Path;
use std::process::Stdio;

#[cfg(unix)]
use rasm_cli::process::environment::shell;
use rasm_cli::process::exited;
use tempfile::TempDir;
use tokio::io::AsyncWriteExt as _;
#[cfg(unix)]
use tokio::process::Command;
#[cfg(unix)]
use tokio::time::Instant;
use tokio::time::timeout;
use tokio_test::{assert_pending, assert_ready};

#[cfg(unix)]
use super::GRACE;
use super::{BOUND, peer, ready_reader};
use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[cfg(unix)]
fn fixture_shell(directory: &Path) -> Command {
    let mut command = rasm_testing::isolated("bash", directory);
    command.args(["--noprofile", "--norc"]).envs([("SHELL", "bash"), ("USER", "fixture"), ("LOGNAME", "fixture")]);
    command
}

#[tokio::test]
async fn watching_live_process_waits_for_actual_exit() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut child = peer(folder.path(), "wait-input").stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
    let pid = child.id().and_then(NonZero::new).ok_or(Location::caller())?;
    let _reader = ready_reader(child.stdout.take().ok_or(Location::caller())?).await?;
    let mut watching = pin!(exited(pid));
    let before_exit = poll_fn(|context| Poll::Ready(watching.as_mut().poll(context))).await;
    assert_pending!(before_exit);
    child.stdin.take().ok_or(Location::caller())?.write_all(&[37]).await?;
    timeout(BOUND, watching).await??;
    assert_eq!(timeout(BOUND, child.wait()).await??.code(), Some(37));
    drop(child);
    let mut gone = pin!(exited(pid));
    let after_exit = poll_fn(|context| Poll::Ready(gone.as_mut().poll(context))).await;
    assert_ready!(after_exit)?;
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn terminal_detach_is_safe_for_process_without_controlling_terminal() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut child = peer(folder.path(), "detach").stdin(Stdio::null()).stdout(Stdio::null()).spawn()?;
    assert_eq!(timeout(BOUND, child.wait()).await??.code(), Some(0));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn terminal_detach_releases_the_peers_own_controlling_terminal() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut child = peer(folder.path(), "detach-tty").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::inherit()).spawn()?;
    let status = timeout(BOUND, child.wait()).await??;
    assert_eq!(status.code(), Some(0), "{status}");
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn shell_rejects_missing_working_directory_as_spawn_error() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = fixture_shell(folder.path());
    command.current_dir(folder.path().join("missing"));
    let program = command.as_std().get_program().to_owned();
    let result = timeout(BOUND, shell(command, Instant::now() + BOUND, GRACE)).await?;
    assert_eq!(result.err().map(|error| (error.program, error.source.kind())), Some((program, io::ErrorKind::NotFound)));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn shell_returns_fixture_account_identity() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let got = timeout(BOUND, shell(fixture_shell(folder.path()), Instant::now() + BOUND, GRACE)).await??.into_iter().collect::<std::collections::BTreeMap<_, _>>();
    assert_eq!(got.get(OsStr::new("USER")).map(OsString::as_os_str), Some(OsStr::new("fixture")));
    assert_eq!(got.get(OsStr::new("HOME")).map(OsString::as_os_str), Some(folder.path().as_os_str()));
    assert_eq!(got.get(OsStr::new("SHELL")).map(OsString::as_os_str), Some(OsStr::new("bash")));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn shell_with_no_startup_budget_reports_deadline() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let result = timeout(BOUND, shell(fixture_shell(folder.path()), Instant::now(), GRACE)).await?;
    assert_eq!(result.err().map(|error| error.source.kind()), Some(io::ErrorKind::TimedOut));
    Ok(())
}
