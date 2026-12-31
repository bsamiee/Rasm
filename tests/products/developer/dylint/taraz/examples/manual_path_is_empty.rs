#![cfg_attr(dylint_lib = "taraz", allow(forwarding_function, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::cell::Cell;
use core::hint::black_box;
use core::ops::Deref;
use std::path::{Component, Path, PathBuf};

// --- [TYPES] ---------------------------------------------------------------------------

struct Projected {
    path: PathBuf,
    reads: Cell<u32>,
}

impl Projected {
    fn is_empty(&self) -> bool { true }
}

impl Deref for Projected {
    type Target = Path;

    fn deref(&self) -> &Self::Target {
        self.reads.update(|reads| reads + 1);
        &self.path
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn blank(path: &Path) -> bool { path.as_os_str().is_empty() } //~ manual_path_is_empty

fn blank_owned(path: &PathBuf) -> bool { path.as_os_str().is_empty() } //~ manual_path_is_empty

fn joined(root: &Path, child: &str) -> bool { root.join(child).as_os_str().is_empty() } //~ manual_path_is_empty

fn qualified(path: &Path) -> bool { std::ffi::OsStr::is_empty(Path::as_os_str(path)) } //~ manual_path_is_empty

fn projected(path: &Projected) -> bool { path.as_os_str().is_empty() } //~ manual_path_is_empty

fn blank_component(component: Component<'_>) -> bool { component.as_os_str().is_empty() }

fn direct(path: &Path) -> bool { path.is_empty() }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let root = PathBuf::from("root");
    black_box([blank(&root), blank_owned(&root), joined(&root, "child"), blank_component(Component::CurDir), direct(&root), qualified(&root)]);
    let view = Projected { path: root, reads: Cell::new(0) };
    black_box((projected(&view), view.is_empty(), view.reads.get()));
}
