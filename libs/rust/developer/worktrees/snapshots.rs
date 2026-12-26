use std::collections::HashSet;
use std::fs::File;
use std::io;
use std::path::PathBuf;
use std::process::Stdio;

use etcetera::base_strategy::{BaseStrategy as _, Xdg};
use itertools::Itertools as _;
use tempfile::NamedTempFile;

use crate::command::{command, read_text, run, text};
use crate::packs::{History, thin_pack};
use crate::patches::{Patch, patch_paths};
use crate::{GitError, PatchOutcome, Worktree};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Snapshot {
    pub mut(self) tree: String,
    pub mut(self) commit: String,
    pub mut(self) added: Vec<String>,
    pub mut(self) excludes: Vec<String>,
}

impl Snapshot {
    pub fn committed(worktree: &Worktree) -> Result<Self, GitError> {
        let tree = run(command(&worktree.root, &["rev-parse", &format!("{}^{{tree}}", worktree.head)]), &[], Stdio::piped())?;
        Ok(Self { tree: text(&tree), commit: worktree.head.clone(), added: Vec::new(), excludes: Vec::new() })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Storage<'namespace> {
    namespace: &'namespace str,
}

impl<'namespace> Storage<'namespace> {
    #[must_use]
    pub const fn new(namespace: &'namespace str) -> Self { Self { namespace } }

    pub fn snapshot(self, worktree: &Worktree) -> Result<Snapshot, GitError> {
        let _lock = self.lock(worktree)?;
        let index = worktree.git_dir.join(format!("{}-index", self.namespace));
        let original = &worktree.index;
        let missing = |error: io::Error| (error.kind() == io::ErrorKind::NotFound).ok_or(error);
        fs_err::remove_file(&index).or_else(missing).map_err(GitError::io("discarding the private Git index"))?;
        fs_err::copy(original, &index)
            .and_then(|_| fs_err::OpenOptions::new().write(true).open(&index)?.file().set_modified(fs_err::metadata(original)?.modified()?))
            .or_else(missing)
            .map_err(GitError::io("copying the Git index"))?;
        let staged = |args: &[&str]| {
            let mut command = command(&worktree.root, args);
            command.env("GIT_INDEX_FILE", &index);
            run(command, &[], Stdio::piped())
        };
        staged(&["add", "-A"])?;
        let tree = text(&staged(&["write-tree"])?);
        let added = run(command(&worktree.root, &["--no-optional-locks", "diff", "--name-only", "--no-renames", "--diff-filter=A", "-z", "HEAD"]), &[], Stdio::piped())?;
        let added = String::from_utf8_lossy(&added).split_terminator('\0').map(str::to_owned).collect();
        Ok(Snapshot { commit: self.record(worktree, &tree)?, tree, added, excludes: excludes(worktree) })
    }

    pub fn thin_pack(self, worktree: &Worktree, history: History, wanted: &[&str], known: &[String]) -> Result<Option<NamedTempFile>, GitError> {
        thin_pack(worktree, history, wanted, known, self.namespace)
    }

    pub fn apply(self, worktree: &Worktree, bytes: &[u8]) -> Result<PatchOutcome, GitError> {
        let _lock = self.lock(worktree)?;
        let patch = Patch::store(worktree, self.namespace, bytes)?;
        let listed = patch.numstat(false)?;
        let refused = (!patch.apply(&[])?.status.success())
            .then(|| {
                let reversed = patch.numstat(true)?;
                patch_paths(&listed)
                    .zip(patch_paths(&reversed).rev())
                    .map(|(path, reverse)| patch.refusal(path, reverse).map(|reason| reason.map(|reason| (path, reason))))
                    .flatten_ok()
                    .collect::<Result<Vec<_>, _>>()
            })
            .transpose()?
            .unwrap_or_default();
        let (conflicts, reasons): (Vec<_>, Vec<_>) = refused.into_iter().unzip();
        let names = |bytes| String::from_utf8_lossy(bytes).into_owned();
        match conflicts.as_slice() {
            [] => Ok(PatchOutcome::Applied { files: patch_paths(&listed).map(names).collect() }),
            _ => {
                let refused: HashSet<_> = conflicts.iter().copied().collect();
                let applied = patch_paths(&listed).filter(|path| !refused.contains(path)).map(names).collect();
                Ok(PatchOutcome::Conflict { files: conflicts.into_iter().map(names).collect(), applied, kept: patch.keep()?, reason: reasons.join("\n") })
            }
        }
    }

    pub fn retain(self, worktree: &Worktree, bytes: &[u8]) -> Result<PatchOutcome, GitError> {
        let patch = Patch::store(worktree, self.namespace, bytes)?;
        let files = patch_paths(&patch.numstat(false)?).map(|path| String::from_utf8_lossy(path).into_owned()).collect();
        Ok(PatchOutcome::Kept { files, kept: patch.keep()? })
    }

    fn record(self, worktree: &Worktree, tree: &str) -> Result<String, GitError> {
        let reference = format!("refs/worktree/{}/wip", self.namespace);
        let args = ["rev-parse", &format!("{reference}^{{commit}}"), &format!("{reference}^{{tree}}"), &format!("{reference}^1")];
        let held = read_text(&worktree.root, &args)?;
        match held.as_deref().and_then(|held| held.lines().collect_array()) {
            Some([commit, existing_tree, parent]) if existing_tree == tree && parent == worktree.head => Ok(commit.to_owned()),
            _ => {
                let name = self.namespace;
                let email = format!("{name}@localhost");
                let mut commit = command(&worktree.root, &["commit-tree", tree, "-p", &worktree.head, "-m", &format!("{name} snapshot")]);
                commit.envs(["GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME"].map(|key| (key, name))).envs(["GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"].map(|key| (key, &email)));
                let hash = text(&run(commit, &[], Stdio::piped())?);
                run(command(&worktree.root, &["update-ref", &reference, &hash]), &[], Stdio::piped()).map(|_| hash)
            }
        }
    }

    fn lock(self, worktree: &Worktree) -> Result<File, GitError> {
        let path = worktree.git_dir.join(format!("{}-sync.lock", self.namespace));
        rasm_files::lock(&path).map_err(GitError::io(format!("locking {}", path.display())))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn excludes(worktree: &Worktree) -> Vec<String> {
    let stated = read_text(&worktree.root, &["config", "--type=path", "--get", "core.excludesFile"]).ok().flatten().map(PathBuf::from);
    let global = stated.map(|path| worktree.root.join(path)).or_else(|| Xdg::new().ok().map(|folders| folders.config_dir().join("git/ignore")));
    let global = global.and_then(|file| fs_err::read_to_string(file).ok()).unwrap_or_default();
    let local = fs_err::read_to_string(&worktree.exclude).unwrap_or_default();
    global.lines().chain(local.lines()).filter(|line| !line.is_empty() && !line.starts_with('#')).map(str::to_owned).collect()
}
