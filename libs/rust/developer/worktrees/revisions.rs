use std::path::Path;

use crate::command::{capture, git, query, run, text};
use crate::{GitError, References};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct TreeChanges(Vec<u8>);

impl TreeChanges {
    #[must_use]
    pub fn bytes(&self) -> &[u8] { &self.0 }

    pub fn paths(&self) -> impl Iterator<Item = &[u8]> { self.0.split(|&byte| byte == 0).skip(1).step_by(2) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn commit(root: &Path, name: &str) -> Result<Option<String>, GitError> { query(root, &["rev-parse", "-q", "--verify", "--end-of-options", &format!("{name}^{{commit}}")]) }

pub fn default_branch(root: &Path, remote: &str, fallbacks: &[&str]) -> Result<Option<(String, String)>, GitError> {
    Ok(References::remote(root, remote, false)?.default_branch(remote, fallbacks).map(|branch| (text(branch.name), branch.object.to_owned())))
}

pub fn empty_tree(root: &Path) -> Result<String, GitError> { run(&mut git(root, &["hash-object", "-t", "tree", "--stdin"])).map(|bytes| text(&bytes)) }

pub fn changes(root: &Path, from: &str, to: &str, pathspecs: Option<&[String]>) -> Result<TreeChanges, GitError> {
    match pathspecs {
        Some([]) => Ok(TreeChanges::default()),
        paths => run(git(root, &["diff-tree", "-r", "-z", "--raw", "--no-renames", "--end-of-options", from, to, "--"]).args(paths.unwrap_or_default())).map(TreeChanges),
    }
}

pub fn is_ancestor(root: &Path, ancestor: &str, descendant: &str) -> Result<bool, GitError> {
    capture(&mut git(root, &["merge-base", "--is-ancestor", "--", ancestor, descendant])).map(|output| output.status.success())
}

pub fn tracked_matches(root: &Path, revision: &str) -> Result<bool, GitError> {
    capture(&mut git(root, &["diff", "--quiet", "--end-of-options", revision, "--"])).map(|output| output.status.success())
}

pub fn commits_between(root: &Path, before: &str, after: &str) -> Result<Option<u64>, GitError> {
    query(root, &["rev-list", "--count", "--end-of-options", &format!("{before}..{after}"), "--"])?
        .map(|count| count.parse().map_err(std::io::Error::other).map_err(GitError::io("reading the commit count")))
        .transpose()
}
