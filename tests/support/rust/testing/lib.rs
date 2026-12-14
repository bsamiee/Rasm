use core::panic::AssertUnwindSafe;
use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::process::{ExitCode, Termination};
use std::{env, io, panic};

use futures::FutureExt as _;
use tempfile::TempDir;
use tokio::process::Command;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum Scope {
    #[error(transparent)]
    Folder(#[from] io::Error),
    #[error("test failed, its folder kept at {}", kept.display())]
    Kept { kept: PathBuf },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub async fn scoped<T>(within: &Path, test: impl AsyncFnOnce(&Path) -> T) -> Result<(), Scope>
where T: Termination {
    let folder = TempDir::new_in(within)?;
    match AssertUnwindSafe(async { test(folder.path()).await }).catch_unwind().await.map(Termination::report) {
        Ok(ExitCode::SUCCESS) => Ok(folder.close()?),
        _ => Err(Scope::Kept { kept: folder.keep() }),
    }
}

pub fn scoped_sync<T>(within: &Path, test: impl FnOnce(&Path) -> T) -> Result<(), Scope>
where T: Termination {
    let folder = TempDir::new_in(within)?;
    match panic::catch_unwind(AssertUnwindSafe(|| test(folder.path()))).map(Termination::report) {
        Ok(ExitCode::SUCCESS) => Ok(folder.close()?),
        _ => Err(Scope::Kept { kept: folder.keep() }),
    }
}

#[must_use]
pub fn isolated(program: impl AsRef<OsStr>, dir: &Path) -> Command {
    let mut command = Command::new(program);
    #[expect(clippy::disallowed_methods, reason = "isolated preserves executable and system library resolution after env_clear")]
    command
        .env_clear()
        .current_dir(dir)
        .env("HOME", dir)
        .env("TMPDIR", dir)
        .envs(["PATH", "SystemRoot"].into_iter().filter_map(|name| env::var_os(name).map(|value| (name, value))))
        .kill_on_drop(true);
    command
}
