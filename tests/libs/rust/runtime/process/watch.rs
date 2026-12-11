use core::future::poll_fn;
use core::num::NonZero;
use core::pin::pin;
use core::task::Poll;
#[cfg(unix)]
use core::time::Duration;
#[cfg(unix)]
use std::io;
use std::process::Stdio;

use rasm_process::exited;
#[cfg(unix)]
use rasm_process::login;
use tempfile::TempDir;
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::time::timeout;
use tokio_test::{assert_pending, assert_ready};

#[cfg(unix)]
use crate::GRACE;
use crate::{BOUND, Failure, Missing, peer};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test]
async fn watching_live_process_waits_for_actual_exit() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut child = peer(folder.path(), "wait-input").stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
    let pid = child.id().and_then(NonZero::new).ok_or(Failure::Missing(Missing::Pid))?;
    let mut reader = BufReader::new(child.stdout.take().ok_or(Failure::Missing(Missing::Stdout))?);
    let mut started = String::new();
    timeout(BOUND, reader.read_line(&mut started)).await??;
    assert_eq!(started, "ready\n");
    let mut watching = pin!(exited(pid));
    let before_exit = poll_fn(|context| Poll::Ready(watching.as_mut().poll(context))).await;
    assert_pending!(before_exit);
    child.stdin.take().ok_or(Failure::Missing(Missing::Stdin))?.write_all(&[37]).await?;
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
async fn login_rejects_missing_working_directory_as_shell_error() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let account = nix::unistd::User::from_uid(nix::unistd::Uid::effective()).map_err(io::Error::from)?.ok_or(Failure::Missing(Missing::User))?;
    let result = timeout(BOUND, login(&folder.path().join("missing"), GRACE, GRACE)).await?;
    assert_eq!(result.err().map(|error| (error.program, error.source.kind())), Some((account.shell.into(), io::ErrorKind::NotFound)));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn login_returns_current_account_identity() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let account = nix::unistd::User::from_uid(nix::unistd::Uid::effective()).map_err(io::Error::from)?.ok_or(Failure::Missing(Missing::User))?;
    let got = timeout(BOUND, login(folder.path(), BOUND, GRACE)).await??.into_iter().collect::<std::collections::BTreeMap<_, _>>();
    assert_eq!(got.get(std::ffi::OsStr::new("USER")), Some(&account.name.into()));
    assert_eq!(got.get(std::ffi::OsStr::new("HOME")), Some(&account.dir.into()));
    assert_eq!(got.get(std::ffi::OsStr::new("SHELL")), Some(&account.shell.into()));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn login_with_no_startup_budget_reports_deadline() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let result = timeout(BOUND, login(folder.path(), Duration::ZERO, GRACE)).await?;
    assert_eq!(result.err().map(|error| error.source.kind()), Some(io::ErrorKind::TimedOut));
    Ok(())
}
