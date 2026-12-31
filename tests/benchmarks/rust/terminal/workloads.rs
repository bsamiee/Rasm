use core::time::Duration;
use std::io;

use rasm_bench::Case;
use tempfile::TempDir;
use tokio::process::{Child, Command};
use tokio::runtime::{Builder, Runtime};

// --- [MODULES] -------------------------------------------------------------------------

mod console;
mod process;

#[cfg(unix)]
mod tui;

// --- [VALUES] --------------------------------------------------------------------------

const RESPONSE_LIMIT: Duration = Duration::from_secs(30);

// --- [TYPES] ---------------------------------------------------------------------------

struct Peer {
    child: Child,
    runtime: Runtime,
    _folder: TempDir,
}

impl Peer {
    fn spawn(executable: &str, configure: impl FnOnce(&mut Command)) -> io::Result<Self> {
        let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
        let runtime = Builder::new_current_thread().enable_all().build()?;
        let mut command = rasm_testing::process::isolated(executable, folder.path())?;
        _ = command.args(["--log-target", "stderr", "--log-level", "off", "--sdk-disabled", "true", "--color", "never"]);
        configure(&mut command);
        let child = {
            let _entered = runtime.enter();
            command.spawn()?
        };
        Ok(Self { child, runtime, _folder: folder })
    }
}

impl Drop for Peer {
    fn drop(&mut self) {
        drop(self.child.start_kill());
        drop(self.runtime.block_on(self.child.wait()));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let common = console::cases().chain(process::cases());
    cfg_select! {
        unix => common.chain(tui::cases()),
        _ => common,
    }
}
