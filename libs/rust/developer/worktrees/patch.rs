use core::iter;
use core::ops::ControlFlow::{Break, Continue};
use std::ffi::OsStr;
use std::io;
use std::path::{Path, PathBuf};

use bstr::BString;
use either::Either::{Left, Right};
use itertools::Itertools as _;
use serde_with::DisplayFromStr;
use tempfile::{Builder, NamedTempFile};

use crate::command::{attempt, git, run};
use crate::{GitError, Worktree};

// --- [TYPES] ---------------------------------------------------------------------------

#[serde_with::apply(Vec<BString> => #[serde_as(as = "Vec<DisplayFromStr>")])]
#[serde_with::serde_as]
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, strum::IntoStaticStr)]
#[serde(tag = "status", rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub enum PatchOutcome {
    Applied {
        files: Vec<BString>,
    },
    Conflict {
        files: Vec<BString>,
        applied: Vec<BString>,
        patch: PathBuf,
        #[serde(skip)]
        reason: String,
    },
    Kept {
        files: Vec<BString>,
        patch: PathBuf,
    },
}

#[derive(Debug)]
pub struct Patch<'tree> {
    worktree: &'tree Worktree,
    directory: &'tree Path,
    namespace: &'tree str,
    pub mut(self) file: NamedTempFile,
}

impl<'tree> Patch<'tree> {
    pub fn new(worktree: &'tree Worktree, namespace: &'tree str) -> Result<Self, GitError> {
        let file = Builder::new().prefix(&format!("{namespace}-")).suffix(".patch").tempfile_in(worktree.repo.git_dir()).map_err(GitError::io("creating the patch"))?;
        Ok(Self { worktree, directory: &worktree.root, namespace, file })
    }

    #[must_use]
    pub fn in_directory(self, directory: &'tree Path) -> Self { Self { directory, ..self } }

    pub fn retain(self) -> Result<PatchOutcome, GitError> {
        self.process(|patch| Ok(PatchOutcome::Kept { files: paths(&patch.statistics([])?).map(BString::from).collect(), patch: patch.file.path().to_owned() }))
    }

    pub fn apply(self) -> Result<PatchOutcome, GitError> {
        self.process(|patch| {
            let _lock = patch.worktree.lock(patch.namespace)?;
            match attempt(patch.statistics(["--apply"]))? {
                Continue(stats) => Ok(PatchOutcome::Applied { files: paths(&stats).map(BString::from).collect() }),
                Break(_) => patch.apply_separately(),
            }
        })
    }

    fn process(mut self, operation: impl FnOnce(&Self) -> Result<PatchOutcome, GitError>) -> Result<PatchOutcome, GitError> {
        let outcome = operation(&self);
        self.file.disable_cleanup(!matches!(outcome, Ok(PatchOutcome::Applied { .. })));
        outcome.map_err(|source| GitError::io(format!("processing the patch kept at {}", self.file.path().display()))(io::Error::other(source)))
    }

    fn apply_separately(&self) -> Result<PatchOutcome, GitError> {
        let forward = self.statistics([])?;
        let reversed = self.statistics(["--reverse"])?;
        let select = |path: &[u8], options: &[&str]| {
            let escaped = path.iter().copied().flat_map(|byte| iter::chain(matches!(byte, b'\\' | b'[' | b'*' | b'?').then_some(b'\\'), [byte])).collect_vec();
            let literal = gix_path::from_bstring(escaped)?;
            attempt(self.run(iter::chain(options.iter().map(OsStr::new), [OsStr::new("--include"), literal.as_os_str()])))
        };
        let outcomes = paths(&forward).zip(paths(&reversed).rev()).map(|(path, reverse)| {
            let name = BString::from(path);
            let refused = select(path, &[])?.break_value().map(|reason| select(reverse, &["--check", "--reverse"]).map(|check| check.is_break().then_some(reason))).transpose()?.flatten();
            Ok::<_, GitError>(match refused {
                None => Left(name),
                Some(reason) => Right((name, reason)),
            })
        });
        let (applied, (files, reasons)): (Vec<_>, (Vec<_>, Vec<_>)) = outcomes.process_results(|results| results.partition_map(core::convert::identity))?;
        Ok(match &files {
            [] => PatchOutcome::Applied { files: applied },
            _ => PatchOutcome::Conflict { files, applied, patch: self.file.path().to_owned(), reason: reasons.join("\n") },
        })
    }

    fn statistics(&self, options: impl IntoIterator<Item = &'static str>) -> Result<Vec<u8>, GitError> { self.run(iter::chain(["--numstat", "-z"], options)) }

    fn run(&self, options: impl IntoIterator<Item = impl AsRef<OsStr>>) -> Result<Vec<u8>, GitError> {
        run(git(self.worktree, &["apply"]).current_dir(self.directory).env("GIT_WORK_TREE", self.directory).args(options).arg("--").arg(self.file.path()))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn paths(listed: &[u8]) -> impl DoubleEndedIterator<Item = &[u8]> { listed.split(|&byte| byte == 0).filter_map(|entry| entry.splitn(3, |&byte| byte == b'\t').nth(2)) }
