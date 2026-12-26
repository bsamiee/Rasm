use core::mem::DropGuard;
#[cfg(feature = "capture")]
use core::time::Duration;
#[cfg(feature = "supervision")]
use std::ffi::OsString;
use std::io::{self, Write as _};
use std::process::{Child, Command, Output, Stdio};
use std::{panic, thread};

#[cfg(feature = "capture")]
use futures::future;
#[cfg(feature = "capture")]
use tokio::io::AsyncWriteExt as _;
#[cfg(feature = "capture")]
use tokio::runtime::{Builder, Handle, TryCurrentError};
use tokio::task::{self, JoinError};
#[cfg(feature = "capture")]
use tokio::time::error::Elapsed;
#[cfg(feature = "capture")]
use tokio::time::timeout;

// --- [TYPES] ---------------------------------------------------------------------------

#[cfg(feature = "supervision")]
#[derive(Debug, thiserror::Error)]
#[error("{} failed", program.display())]
pub struct ProgramError {
    pub program: OsString,
    pub source: io::Error,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub async fn blocking<T>(effect: impl FnOnce() -> T + Send + 'static) -> Result<T, JoinError>
where T: Send + 'static {
    let task = task::spawn_blocking(effect);
    let _abort = DropGuard::new(task.abort_handle(), |handle| handle.abort());
    task.await.or_else(|failure| match failure.try_into_panic() {
        Ok(payload) => panic::resume_unwind(payload),
        Err(cancelled) => Err(cancelled),
    })
}

pub fn output_with_input(command: &mut Command, stdout: Stdio, input: &[u8]) -> io::Result<Output> {
    command.stdout(stdout).stderr(Stdio::piped());
    match input {
        [] => command.stdin(Stdio::null()).output(),
        input => fed_output(command.stdin(Stdio::piped()).spawn()?, input),
    }
}

fn fed_output(mut child: Child, input: &[u8]) -> io::Result<Output> {
    thread::scope(|scope| {
        let feeding = child.stdin.take().ok_or_else(|| io::Error::from(io::ErrorKind::BrokenPipe)).and_then(|mut pipe| thread::Builder::new().spawn_scoped(scope, move || pipe.write_all(input)));
        match feeding {
            Ok(writer) => captured(child.wait_with_output(), writer.join().unwrap_or_else(|panicked| panic::resume_unwind(panicked))),
            Err(error) => child.kill().and(child.wait()).and(Err(error)),
        }
    })
}

fn captured(output: io::Result<Output>, input: io::Result<()>) -> io::Result<Output> {
    let output = output?;
    match input {
        Err(error) if output.status.success() && error.kind() != io::ErrorKind::BrokenPipe => Err(error),
        _ => Ok(output),
    }
}

#[cfg(feature = "capture")]
pub fn drive<T>(work: impl Future<Output = T>) -> io::Result<T> {
    let executor = Builder::new_current_thread().enable_all().build()?;
    let completed = executor.block_on(work);
    executor.shutdown_background();
    Ok(completed)
}

#[cfg(feature = "capture")]
pub fn capture(command: Command, stdout: Stdio, input: &[u8], limit: Duration) -> io::Result<Option<Output>> {
    let execute = || drive(capture_async(command.into(), stdout, input, limit)).flatten();
    match Handle::try_current() {
        Ok(_) => thread::scope(|scope| thread::Builder::new().spawn_scoped(scope, execute)?.join().unwrap_or_else(|panicked| panic::resume_unwind(panicked))),
        Err(TryCurrentError { .. }) => execute(),
    }
}

#[cfg(feature = "capture")]
pub async fn capture_async(mut command: tokio::process::Command, stdout: Stdio, input: &[u8], limit: Duration) -> io::Result<Option<Output>> {
    let mut child = command.stdin(Stdio::piped()).stdout(stdout).stderr(Stdio::piped()).kill_on_drop(true).spawn()?;
    let mut stdin = child.stdin.take().ok_or(io::ErrorKind::BrokenPipe)?;
    let feeding = async move { stdin.write_all(input).await };
    match timeout(limit, future::join(child.wait_with_output(), feeding)).await {
        Ok((output, written)) => captured(output, written).map(Some),
        Err(Elapsed { .. }) => Ok(None),
    }
}
