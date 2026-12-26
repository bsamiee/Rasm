use std::ffi::OsStr;
use std::path::{self, Path};
use std::process::{self, Stdio};
use std::{env, io};

#[cfg(unix)]
use nix::sys::signal::{Signal, kill};
#[cfg(unix)]
use nix::unistd::Pid;
use tokio::process::Command;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn isolated(program: impl AsRef<OsStr>, dir: &Path) -> io::Result<Command> {
    let mut command = Command::from(isolated_sync(program, dir)?);
    command.kill_on_drop(true);
    Ok(command)
}

pub fn isolated_sync(program: impl AsRef<OsStr>, dir: &Path) -> io::Result<process::Command> {
    let resolved;
    let folder = match dir {
        absolute if absolute.is_absolute() => absolute,
        relative => {
            resolved = path::absolute(relative)?;
            &resolved
        }
    };

    let directories: &[&str] = cfg_select! {
        windows => &["USERPROFILE", "APPDATA", "LOCALAPPDATA", "TEMP", "TMP"],
        _ => &[],
    };
    let mut command = process::Command::new(program);
    command
        .env_clear()
        .current_dir(folder)
        .envs(core::iter::chain(["HOME", "TMPDIR"], directories.iter().copied()).map(|name| (name, folder)))
        .envs(["PATH", "SystemRoot"].into_iter().filter_map(|name| env::var_os(name).map(|value| (name, value))))
        .stdin(Stdio::null());
    Ok(command)
}

#[cfg(unix)]
pub fn signal(pid: u32, signal: Signal) -> io::Result<()> {
    let id = pid.checked_cast::<i32>().filter(|&value| value > 0).ok_or(io::ErrorKind::InvalidInput)?;
    kill(Pid::from_raw(id), signal).map_err(io::Error::from)
}
