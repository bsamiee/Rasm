#![feature(deref_patterns, mut_restriction)]

// --- [MODULES] -------------------------------------------------------------------------

mod command;
mod errors;
mod pack;
mod patch;
mod snapshot;
mod worktree;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::GitError;
pub use pack::{History, Pack};
pub use patch::{Patch, PatchOutcome};
pub use snapshot::Snapshot;
pub use worktree::{Remote, TreeChanges, Worktree};
