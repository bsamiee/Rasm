use std::process::{Child, Command};

use rasm_bench::{Case, must};
use tempfile::TempDir;

// --- [SERVICES] ------------------------------------------------------------------------

struct Peer {
    child: Child,
    _folder: TempDir,
}

impl Peer {
    fn spawn(executable: &str, configure: impl FnOnce(&mut Command)) -> Self {
        let folder = must(TempDir::new_in(env!("CARGO_TARGET_TMPDIR")));
        let mut command = rasm_testing::process::isolated(executable, folder.path()).into_std();
        _ = command.args(["--log-target", "stderr", "--log-level", "off", "--sdk-disabled", "true", "--color", "never"]);
        configure(&mut command);
        Self { child: must(command.spawn()), _folder: folder }
    }
}

impl Drop for Peer {
    fn drop(&mut self) {
        drop(self.child.kill());
        drop(self.child.wait());
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod console;
mod process;
#[cfg(unix)]
mod tui;

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let common = console::cases().chain(process::cases());
    cfg_select! {
        unix => common.chain(tui::cases()),
        _ => common,
    }
}
