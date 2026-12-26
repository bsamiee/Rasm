use std::io;

use bstr::ByteSlice as _;
use etcetera::base_strategy::{BaseStrategy as _, Xdg};
use itertools::Itertools as _;

use crate::command::{git, query, run, text};
use crate::{GitError, Worktree};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Snapshot {
    pub mut(self) tree: String,
    pub mut(self) commit: String,
    added: Vec<u8>,
    excludes: [Vec<u8>; 2],
}

impl Snapshot {
    pub fn committed(worktree: &Worktree) -> Result<Self, GitError> {
        let tree = run(&mut git(&worktree.root, &["rev-parse", &format!("{}^{{tree}}", worktree.head)]))?;
        Ok(Self { tree: text(&tree), commit: worktree.head.clone(), added: Vec::new(), excludes: [Vec::new(), Vec::new()] })
    }

    pub fn capture(worktree: &Worktree, namespace: &str) -> Result<Self, GitError> {
        let _lock = worktree.lock(namespace)?;
        let index = worktree.git_dir.join(format!("{namespace}-index"));
        let Worktree { root, index: original, .. } = worktree;
        let missing = |error: io::Error| (error.kind() == io::ErrorKind::NotFound).ok_or(error);
        fs_err::remove_file(&index).or_else(missing).map_err(GitError::io("discarding the private Git index"))?;
        fs_err::copy(original, &index)
            .and_then(|_| fs_err::OpenOptions::new().write(true).open(&index)?.file().set_modified(fs_err::metadata(original)?.modified()?))
            .or_else(missing)
            .map_err(GitError::io("copying the Git index"))?;
        let staged = |args: &[&str]| run(git(root, args).env("GIT_INDEX_FILE", &index));
        staged(&["add", "-A"])?;
        let tree = text(&staged(&["write-tree"])?);
        let added = run(&mut git(root, &["--no-optional-locks", "diff", "--name-only", "--no-renames", "--diff-filter=A", "-z", &worktree.head, "--"]))?;
        let commit = record(worktree, namespace, &tree)?;
        let global = query(root, &["config", "--type=path", "--get", "core.excludesFile"])?.map(|path| root.join(path)).or_else(|| Some(Xdg::new().ok()?.config_dir().join("git/ignore")));
        let read = |file: &std::path::Path| rasm_files::read_optional(file).map(Option::unwrap_or_default).map_err(GitError::io(format!("reading {}", file.display())));
        let excludes = [global.as_deref().map(read).transpose()?.unwrap_or_default(), read(&worktree.exclude)?];
        Ok(Self { tree, commit, added, excludes })
    }

    pub fn added(&self) -> impl Iterator<Item = &[u8]> { self.added.split(|&byte| byte == 0).filter(|path| !path.is_empty()) }

    pub fn excludes(&self) -> impl Iterator<Item = &[u8]> { self.excludes.iter().flat_map(|bytes| bytes.lines()).filter(|line| !line.is_empty() && !line.starts_with(b"#")) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn record(worktree: &Worktree, namespace: &str, tree: &str) -> Result<String, GitError> {
    let reference = format!("refs/worktree/{namespace}/wip");
    let args = ["rev-parse", &format!("{reference}^{{commit}}"), &format!("{reference}^{{tree}}"), &format!("{reference}^1")];
    let Worktree { root, head, .. } = worktree;
    let held = query(root, &args)?;
    match held.as_deref().and_then(|held| held.lines().collect_array()) {
        Some([commit, existing_tree, parent]) if existing_tree == tree && parent == head => Ok(commit.to_owned()),
        _ => {
            let email = format!("{namespace}@localhost");
            let mut commit = git(root, &["commit-tree", tree, "-p", head, "-m", &format!("{namespace} snapshot")]);
            commit.envs(["GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME"].map(|key| (key, namespace))).envs(["GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"].map(|key| (key, &email)));
            let hash = text(&run(&mut commit)?);
            run(&mut git(root, &["update-ref", &reference, &hash])).map(|_| hash)
        }
    }
}
