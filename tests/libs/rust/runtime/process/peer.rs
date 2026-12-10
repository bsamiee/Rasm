use core::time::Duration;
use std::process::{ExitCode, Stdio};
use std::{env, io};

use clap::{Parser, ValueEnum};
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::process::Command;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, ValueEnum)]
enum Mode {
    Echo,
    #[cfg(unix)]
    Standard,
    #[cfg(unix)]
    Term,
    #[cfg(unix)]
    IgnoreTerm,
    #[cfg(unix)]
    Detach,
    #[cfg(unix)]
    DetachTty,
    #[cfg(unix)]
    DetachInherited,
    Leaf,
    Tree,
    Owner,
    Clean,
    WaitInput,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BOUND: Duration = Duration::from_secs(12);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
struct Arguments {
    mode: Mode,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn echo(mut read: impl tokio::io::AsyncRead + Unpin, mut write: impl tokio::io::AsyncWrite + Unpin) -> io::Result<()> {
    tokio::io::copy(&mut read, &mut write).await?;
    write.flush().await?;
    write.shutdown().await
}

#[cfg(unix)]
async fn term(exit: Option<u8>) -> io::Result<ExitCode> {
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    let mut stdout = tokio::io::stdout();
    stdout.write_all(b"ready\n").await?;
    stdout.flush().await?;
    match (tokio::time::timeout(BOUND, term.recv()).await, exit) {
        (Ok(Some(())), Some(code)) => {
            stdout.write_all(b"TERM\n").await?;
            stdout.flush().await?;
            Ok(ExitCode::from(code))
        }
        (Ok(Some(())), None) => {
            stdout.write_all(b"ignored\n").await?;
            stdout.flush().await?;
            tokio::time::sleep(BOUND).await;
            Ok(ExitCode::from(90))
        }
        _ => Ok(ExitCode::from(91)),
    }
}

async fn leaf() -> io::Result<ExitCode> {
    #[cfg(unix)]
    let _term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    let mut stdout = tokio::io::stdout();
    stdout.write_all(format!("{}\n", std::process::id()).as_bytes()).await?;
    stdout.flush().await?;
    tokio::time::sleep(BOUND).await;
    Ok(ExitCode::from(92))
}

async fn tree() -> io::Result<ExitCode> {
    let mut child = Command::new(env::current_exe()?).arg("leaf").stdin(Stdio::null()).stdout(Stdio::piped()).kill_on_drop(true).spawn()?;
    let mut ready = String::new();
    BufReader::new(child.stdout.take().ok_or(io::ErrorKind::BrokenPipe)?).read_line(&mut ready).await?;
    let mut stdout = tokio::io::stdout();
    stdout.write_all(format!("{} {}\n", std::process::id(), ready.trim()).as_bytes()).await?;
    stdout.flush().await?;
    child.wait().await?;
    Ok(ExitCode::from(93))
}

async fn owner() -> io::Result<ExitCode> {
    let mut command = Command::new(env::current_exe()?);
    command.arg("tree").stdin(Stdio::null()).stdout(Stdio::inherit());
    let mut child = rasm_process::grouped(command, Duration::from_millis(100))?;
    child.wait().await?;
    Ok(ExitCode::from(94))
}

#[cfg(unix)]
#[expect(unsafe_code, reason = "TIOCSCTTY attaches only this isolated peer to its newly allocated PTY slave")]
async fn detach_tty() -> io::Result<ExitCode> {
    use std::os::fd::AsRawFd as _;

    nix::ioctl_write_int_bad!(attach, nix::libc::TIOCSCTTY);
    nix::unistd::setsid()?;
    let _hangup = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::hangup())?;
    let pty = nix::pty::openpty(None, None)?;
    unsafe { attach(pty.slave.as_raw_fd(), 0)? };
    let status = Command::new(env::current_exe()?).arg("detach-inherited").stdin(Stdio::null()).kill_on_drop(true).status().await?;
    let code = status.code().ok_or(io::ErrorKind::Interrupted)?;
    Ok(ExitCode::from(u8::try_from(code).map_err(io::Error::other)?))
}

#[cfg(unix)]
fn detach_inherited() -> io::Result<ExitCode> {
    use nix::errno::Errno;
    use nix::fcntl::{self, OFlag};
    use nix::sys::stat::Mode as FileMode;

    let tty = || fcntl::open("/dev/tty", OFlag::O_RDWR | OFlag::O_NOCTTY, FileMode::empty());
    drop(tty()?);
    let _hangup = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::hangup())?;
    rasm_process::detach()?;
    match tty() {
        Err(Errno::ENXIO) => Ok(ExitCode::SUCCESS),
        Err(error) => Err(error.into()),
        Ok(_terminal) => Ok(ExitCode::from(95)),
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[tokio::main(flavor = "current_thread")]
async fn main() -> io::Result<ExitCode> {
    match Arguments::parse().mode {
        Mode::Echo => echo(tokio::io::stdin(), tokio::io::stdout()).await.map(|()| ExitCode::SUCCESS),
        #[cfg(unix)]
        Mode::Standard => {
            let (read, write) = rasm_process::standard()?;
            echo(read, write).await.map(|()| ExitCode::SUCCESS)
        }
        #[cfg(unix)]
        Mode::Term => term(Some(42)).await,
        #[cfg(unix)]
        Mode::IgnoreTerm => term(None).await,
        #[cfg(unix)]
        Mode::Detach => {
            nix::unistd::setsid()?;
            rasm_process::detach().map(|()| ExitCode::SUCCESS)
        }
        #[cfg(unix)]
        Mode::DetachTty => detach_tty().await,
        #[cfg(unix)]
        Mode::DetachInherited => detach_inherited(),
        Mode::Leaf => leaf().await,
        Mode::Tree => tree().await,
        Mode::Owner => owner().await,
        Mode::Clean => Ok(ExitCode::from(17)),
        Mode::WaitInput => {
            let mut stdout = tokio::io::stdout();
            stdout.write_all(b"ready\n").await?;
            stdout.flush().await?;
            let mut byte = [0];
            tokio::io::stdin().read_exact(&mut byte).await?;
            Ok(ExitCode::from(byte[0]))
        }
    }
}
