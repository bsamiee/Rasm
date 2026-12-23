use core::num::NonZero;
use core::panic::Location;
use core::pin::pin;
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
use rasm_cli_tests::peer::Mode;
#[cfg(unix)]
use rasm_testing::process::isolated;
#[cfg(unix)]
use rstest::rstest;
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

// --- [FIXTURES] ------------------------------------------------------------------------

#[cfg(unix)]
fn fixture_shell(directory: &Path) -> io::Result<Command> {
    let mut command = isolated("bash", directory)?;
    command.args(["--noprofile", "--norc"]).envs([("SHELL", "bash"), ("USER", "fixture"), ("LOGNAME", "fixture")]);
    Ok(command)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[tokio::test]
async fn watching_live_process_waits_for_actual_exit() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut child = peer(folder.path(), Mode::WaitInput)?.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
    let pid = child.id().and_then(NonZero::new).ok_or(Location::caller())?;
    let _reader = ready_reader(child.stdout.take().ok_or(Location::caller())?).await?;
    let mut watching = pin!(exited(pid));
    assert_pending!(futures::poll!(watching.as_mut()));
    child.stdin.take().ok_or(Location::caller())?.write_all(&[37]).await?;
    timeout(BOUND, watching).await??;
    assert_eq!(timeout(BOUND, child.wait()).await??.code(), Some(37));
    drop(child);
    assert_ready!(futures::poll!(pin!(exited(pid))))?;
    Ok(())
}

#[cfg(unix)]
#[rstest]
#[case::without_controlling_terminal(Mode::Detach, Stdio::null())]
#[case::with_controlling_terminal(Mode::DetachTty, Stdio::piped())]
#[tokio::test]
async fn terminal_detach_succeeds_with_or_without_a_controlling_terminal(#[case] mode: Mode, #[case] stderr: Stdio) -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let child = peer(folder.path(), mode)?.stdout(Stdio::null()).stderr(stderr).spawn()?;
    let output = timeout(BOUND, child.wait_with_output()).await??;
    assert_eq!(output.status.code(), Some(0), "{}", String::from_utf8_lossy(&output.stderr));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn shell_returns_fixture_account_identity() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let got = timeout(BOUND, shell(fixture_shell(folder.path())?, Instant::now() + BOUND, GRACE)).await??.into_iter().collect::<std::collections::BTreeMap<_, _>>();
    assert_eq!(got.get(OsStr::new("USER")).map(OsString::as_os_str), Some(OsStr::new("fixture")));
    assert_eq!(got.get(OsStr::new("HOME")).map(OsString::as_os_str), Some(folder.path().as_os_str()));
    assert_eq!(got.get(OsStr::new("SHELL")).map(OsString::as_os_str), Some(OsStr::new("bash")));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn shell_rejects_missing_working_directory_as_spawn_error() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = fixture_shell(folder.path())?;
    command.current_dir(folder.path().join("missing"));
    let program = command.as_std().get_program().to_owned();
    let result = timeout(BOUND, shell(command, Instant::now() + BOUND, GRACE)).await?;
    assert_eq!(result.err().map(|error| (error.program, error.source.kind())), Some((program, io::ErrorKind::NotFound)));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn shell_with_no_startup_budget_reports_deadline() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let result = timeout(BOUND, shell(fixture_shell(folder.path())?, Instant::now(), GRACE)).await?;
    assert_eq!(result.err().map(|error| error.source.kind()), Some(io::ErrorKind::TimedOut));
    Ok(())
}
