use core::panic::AssertUnwindSafe;
use std::path::{Path, PathBuf};
use std::process::{ExitCode, Termination};
use std::{io, panic, thread};

use futures::FutureExt as _;
use tempfile::TempDir;
use tokio::runtime::Handle;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum Scope {
    #[error(transparent)]
    Folder(#[from] io::Error),
    #[error("test failed, its folder kept at {}", kept.display())]
    Kept { kept: PathBuf },
}

impl Scope {
    fn completed(folder: TempDir, outcome: &thread::Result<ExitCode>) -> Result<TempDir, Self> {
        match *outcome {
            Ok(ExitCode::SUCCESS) => Ok(folder),
            _ => Err(Self::Kept { kept: folder.keep() }),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn folder_io<T>(operation: impl FnOnce() -> io::Result<T> + Send + 'static) -> io::Result<T>
where T: Send + 'static {
    match Handle::try_current() {
        Ok(runtime) => runtime.spawn_blocking(operation).await.map_err(io::Error::other)?,
        Err(_) => operation(),
    }
}

pub async fn scoped<T>(within: &Path, test: impl AsyncFnOnce(&Path) -> T) -> Result<(), Scope>
where T: Termination {
    let parent = within.to_owned();
    let folder = folder_io(move || TempDir::new_in(parent)).await?;
    let outcome = AssertUnwindSafe(async { test(folder.path()).await.report() }).catch_unwind().await;
    let passed = Scope::completed(folder, &outcome)?;
    Ok(folder_io(|| passed.close()).await?)
}

pub fn scoped_sync<T>(within: &Path, test: impl FnOnce(&Path) -> T) -> Result<(), Scope>
where T: Termination {
    let folder = TempDir::new_in(within)?;
    let outcome = panic::catch_unwind(AssertUnwindSafe(|| test(folder.path()).report()));
    Ok(Scope::completed(folder, &outcome)?.close()?)
}
