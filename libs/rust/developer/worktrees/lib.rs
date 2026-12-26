#![feature(mut_restriction)]

// --- [MODULES] -------------------------------------------------------------------------

mod command;
mod errors;
mod packs;
mod patches;
mod revisions;
mod snapshots;
mod worktree;

pub use errors::GitError;
pub use packs::History;
pub use patches::PatchOutcome;
pub use revisions::{TreeChanges, changes, commit, commits_between, default_branch, empty_tree, is_ancestor, tracked_matches};
pub use snapshots::{Snapshot, Storage};
pub use worktree::{Reference, Worktree, blob, identity, remote_url, root};
