#![feature(allocator_ext)]

use core::panic::AssertUnwindSafe;
use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::process::{ExitCode, Termination};
use std::{env, io, panic, thread};

use futures::FutureExt as _;
use tempfile::TempDir;
use tokio::process::Command;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod allocation;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use allocation::{CountingAlloc, Reallocation, Tally};

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const PNG_1X1: &[u8] = &[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
    0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D, 0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
    0x44, 0xAE, 0x42, 0x60, 0x82,
];

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum Scope {
    #[error(transparent)]
    Folder(#[from] io::Error),
    #[error("test failed, its folder kept at {}", kept.display())]
    Kept { kept: PathBuf },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Scope {
    fn settle(folder: TempDir, outcome: &thread::Result<ExitCode>) -> Result<(), Self> {
        match *outcome {
            Ok(ExitCode::SUCCESS) => folder.close().map_err(Self::from),
            _ => Err(Self::Kept { kept: folder.keep() }),
        }
    }
}

pub async fn scoped<T>(within: &Path, test: impl AsyncFnOnce(&Path) -> T) -> Result<(), Scope>
where T: Termination {
    let folder = TempDir::new_in(within)?;
    let outcome = AssertUnwindSafe(async { test(folder.path()).await.report() }).catch_unwind().await;
    Scope::settle(folder, &outcome)
}

pub fn scoped_sync<T>(within: &Path, test: impl FnOnce(&Path) -> T) -> Result<(), Scope>
where T: Termination {
    let folder = TempDir::new_in(within)?;
    let outcome = panic::catch_unwind(AssertUnwindSafe(|| test(folder.path()).report()));
    Scope::settle(folder, &outcome)
}

#[must_use]
pub fn isolated(program: impl AsRef<OsStr>, dir: &Path) -> Command {
    let mut command = Command::new(program);
    #[expect(clippy::disallowed_methods, reason = "isolated preserves executable and system library resolution after env_clear")]
    command
        .env_clear()
        .current_dir(dir)
        .envs([("HOME", dir), ("TMPDIR", dir)])
        .envs(["PATH", "SystemRoot"].into_iter().filter_map(|name| env::var_os(name).map(|value| (name, value))))
        .kill_on_drop(true);
    #[cfg(windows)]
    command.envs([("USERPROFILE", dir), ("TEMP", dir), ("TMP", dir)]);
    command
}
