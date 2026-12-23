use std::ffi::OsStr;
use std::path::{self, Path};
use std::process::Stdio;
use std::{env, io};

use tokio::process::Command;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[expect(clippy::disallowed_methods, reason = "Programs and system libraries resolve through both variables after `env_clear`")]
pub fn isolated(program: impl AsRef<OsStr>, dir: &Path) -> io::Result<Command> {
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
    let mut command = Command::new(program);
    command
        .env_clear()
        .current_dir(folder)
        .envs(core::iter::chain(["HOME", "TMPDIR"], directories.iter().copied()).map(|name| (name, folder)))
        .envs(["PATH", "SystemRoot"].into_iter().filter_map(|name| env::var_os(name).map(|value| (name, value))))
        .stdin(Stdio::null())
        .kill_on_drop(true);
    Ok(command)
}
