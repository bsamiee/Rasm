use std::path::Path;
use std::process::Stdio;

use crate::GitError;
use crate::command::{capture, command, read_text, run, text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct TreeChanges(Vec<u8>);

impl TreeChanges {
    #[must_use]
    pub fn bytes(&self) -> &[u8] { &self.0 }

    pub fn paths(&self) -> impl Iterator<Item = &[u8]> { self.0.split(|byte| *byte == 0).skip(1).step_by(2) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn commit(root: &Path, name: &str) -> Result<Option<String>, GitError> { read_text(root, &["rev-parse", "-q", "--verify", "--end-of-options", &format!("{name}^{{commit}}")]) }

pub fn default_branch(root: &Path, remote: &str, fallbacks: &[&str]) -> Result<Option<(String, String)>, GitError> {
    let head = read_text(root, &["symbolic-ref", "-q", "--", &format!("refs/remotes/{remote}/HEAD")])?;
    branch_candidates(remote, head.as_deref(), fallbacks).find_map(|branch| commit(root, &branch).map(|commit| commit.map(|commit| (branch, commit))).transpose()).transpose()
}

pub(crate) fn branch_candidates<'name>(remote: &'name str, head: Option<&'name str>, fallbacks: &'name [&'name str]) -> impl Iterator<Item = String> {
    head.map(str::to_owned).into_iter().chain(fallbacks.iter().map(move |branch| format!("refs/remotes/{remote}/{branch}")))
}

pub fn empty_tree(root: &Path) -> Result<String, GitError> { run(command(root, &["hash-object", "-t", "tree", "--stdin"]), &[], Stdio::piped()).map(|bytes| text(&bytes)) }

pub fn changes(root: &Path, from: &str, to: &str, pathspecs: Option<&[String]>) -> Result<TreeChanges, GitError> {
    match pathspecs {
        Some([]) => Ok(TreeChanges::default()),
        paths => {
            let prefix = ["diff-tree", "-r", "-z", "--raw", "--no-renames", "--end-of-options", from, to, "--"];
            let mut compare = command(root, &prefix);
            compare.args(paths.unwrap_or_default());
            run(compare, &[], Stdio::piped()).map(TreeChanges)
        }
    }
}

pub fn is_ancestor(root: &Path, ancestor: &str, descendant: &str) -> Result<bool, GitError> {
    capture(&mut command(root, &["merge-base", "--is-ancestor", "--", ancestor, descendant]), &[], Stdio::piped()).map(|output| output.status.success())
}

pub fn tracked_matches(root: &Path, revision: &str) -> Result<bool, GitError> {
    capture(&mut command(root, &["diff", "--quiet", "--end-of-options", revision, "--"]), &[], Stdio::piped()).map(|output| output.status.success())
}

pub fn commits_between(root: &Path, before: &str, after: &str) -> Result<Option<u64>, GitError> {
    read_text(root, &["rev-list", "--count", "--end-of-options", &format!("{before}..{after}"), "--"]).map(|count| count.and_then(|count| count.parse().ok()))
}
