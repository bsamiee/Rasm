use std::env;
use std::ffi::OsStr;
use std::path::Path;
use std::process::Stdio;

use tokio::process::Command;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn isolated(program: impl AsRef<OsStr>, dir: &Path) -> Command {
    let mut command = Command::new(program);
    #[expect(clippy::disallowed_methods, reason = "isolated preserves executable and system library resolution after env_clear")]
    command
        .env_clear()
        .current_dir(dir)
        .envs([("HOME", dir), ("TMPDIR", dir)])
        .envs(["PATH", "SystemRoot"].into_iter().filter_map(|name| env::var_os(name).map(|value| (name, value))))
        .stdin(Stdio::null())
        .kill_on_drop(true);
    #[cfg(windows)]
    command.envs([("USERPROFILE", dir), ("APPDATA", dir), ("LOCALAPPDATA", dir), ("TEMP", dir), ("TMP", dir)]);
    command
}
