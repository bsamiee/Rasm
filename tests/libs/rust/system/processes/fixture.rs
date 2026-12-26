use core::num::NonZero;
use core::time::Duration;
use std::process::{ExitCode, Stdio};
use std::{env, io};

use clap::Parser;
use rasm_processes_tests::Mode;
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::process::Command;

// --- [VALUES] --------------------------------------------------------------------------

const BOUND: Duration = Duration::from_secs(12);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Parser)]
struct Arguments {
    #[arg(value_enum)]
    mode: Mode,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STREAMS]

async fn echo(mut read: impl tokio::io::AsyncRead + Unpin, mut write: impl tokio::io::AsyncWrite + Unpin) -> io::Result<ExitCode> {
    tokio::io::copy(&mut read, &mut write).await?;
    write.shutdown().await?;
    Ok(ExitCode::SUCCESS)
}

async fn report(text: &str) -> io::Result<()> {
    let mut stdout = tokio::io::stdout();
    stdout.write_all(text.as_bytes()).await?;
    stdout.flush().await
}

// --- [PROCESS_TREES]

async fn owner() -> io::Result<ExitCode> {
    let mut command = Mode::Tree.command(Command::new(env::current_exe()?))?;
    command.stdin(Stdio::null()).stdout(Stdio::inherit());
    let mut child = rasm_processes::Group::spawn(command, Duration::from_millis(100))?;
    child.wait().await?;
    Ok(ExitCode::from(94))
}

async fn tree() -> io::Result<ExitCode> {
    let mut child = Mode::Leaf.command(Command::new(env::current_exe()?))?.stdin(Stdio::null()).stdout(Stdio::piped()).kill_on_drop(true).spawn()?;
    let mut lines = BufReader::new(child.stdout.take().ok_or(io::ErrorKind::BrokenPipe)?).lines();
    let ready = lines.next_line().await?.ok_or(io::ErrorKind::UnexpectedEof)?;
    let leaf = ready.parse::<NonZero<u32>>().map_err(io::Error::other)?;
    let pids = serde_json::to_string(&[std::process::id(), leaf.get()]).map_err(io::Error::other)?;
    report(&format!("{pids}\n")).await?;
    child.wait().await?;
    Ok(ExitCode::from(93))
}

async fn leaf() -> io::Result<ExitCode> {
    #[cfg(unix)]
    let _term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    report(&format!("{}\n", std::process::id())).await?;
    tokio::time::sleep(BOUND).await;
    Ok(ExitCode::from(92))
}

// --- [SIGNALS_AND_TERMINALS]

#[cfg(unix)]
async fn term(exit: Option<u8>) -> io::Result<ExitCode> {
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    report("ready\n").await?;
    match (tokio::time::timeout(BOUND, term.recv()).await, exit) {
        (Ok(Some(())), Some(code)) => {
            report("TERM\n").await?;
            Ok(ExitCode::from(code))
        }
        (Ok(Some(())), None) => {
            report("ignored\n").await?;
            tokio::time::sleep(BOUND).await;
            Ok(ExitCode::from(90))
        }
        _ => Ok(ExitCode::from(91)),
    }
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
    let status = Mode::DetachInherited.command(Command::new(env::current_exe()?))?.stdin(Stdio::null()).kill_on_drop(true).status().await?;
    let code = status.code().ok_or(io::ErrorKind::Interrupted)?;
    Ok(ExitCode::from(u8::try_from(code).map_err(io::Error::other)?))
}

#[cfg(unix)]
fn detach_inherited() -> io::Result<ExitCode> {
    use nix::errno::Errno;
    use nix::fcntl::{self, OFlag};

    let tty = || fcntl::open("/dev/tty", OFlag::O_RDWR | OFlag::O_NOCTTY, nix::sys::stat::Mode::empty());
    drop(tty()?);
    let _hangup = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::hangup())?;
    rasm_processes::stdio::detach()?;
    match tty() {
        Err(Errno::ENXIO) => Ok(ExitCode::SUCCESS),
        Err(error) => Err(error.into()),
        Ok(_terminal) => Ok(ExitCode::from(95)),
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#[tokio::main(flavor = "current_thread")]
async fn main() -> io::Result<ExitCode> {
    match Arguments::parse().mode {
        Mode::Echo => echo(tokio::io::stdin(), tokio::io::stdout()).await,
        #[cfg(unix)]
        Mode::Standard => {
            let (read, write) = rasm_processes::stdio::streams()?;
            echo(read, write).await
        }
        #[cfg(unix)]
        Mode::Term => term(Some(42)).await,
        #[cfg(unix)]
        Mode::IgnoreTerm => term(None).await,
        #[cfg(unix)]
        Mode::Detach => {
            nix::unistd::setsid()?;
            rasm_processes::stdio::detach().map(|()| ExitCode::SUCCESS)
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
            report("ready\n").await?;
            Ok(ExitCode::from(tokio::io::stdin().read_u8().await?))
        }
    }
}
