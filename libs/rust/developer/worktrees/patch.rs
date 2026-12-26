use core::ops::ControlFlow::{Break, Continue};
use std::ffi::{OsStr, OsString};
use std::io;
use std::path::PathBuf;

use bstr::BString;
use either::Either::{Left, Right};
use itertools::Itertools as _;
use serde_with::{DisplayFromStr, serde_as};
use tempfile::{Builder, NamedTempFile};

use crate::command::{attempt, git, run};
use crate::{GitError, Worktree};

// --- [TYPES] ---------------------------------------------------------------------------

#[serde_as]
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, strum::IntoStaticStr)]
#[serde(tag = "status", rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub enum PatchOutcome {
    Applied {
        #[serde_as(as = "Vec<DisplayFromStr>")]
        files: Vec<BString>,
    },
    Conflict {
        #[serde_as(as = "Vec<DisplayFromStr>")]
        files: Vec<BString>,
        #[serde_as(as = "Vec<DisplayFromStr>")]
        applied: Vec<BString>,
        patch: PathBuf,
        #[serde(skip)]
        reason: String,
    },
    Kept {
        #[serde_as(as = "Vec<DisplayFromStr>")]
        files: Vec<BString>,
        patch: PathBuf,
    },
}

#[derive(Debug)]
pub struct Patch<'tree> {
    worktree: &'tree Worktree,
    namespace: &'tree str,
    pub mut(self) file: NamedTempFile,
}

impl<'tree> Patch<'tree> {
    pub fn new(worktree: &'tree Worktree, namespace: &'tree str) -> Result<Self, GitError> {
        let file = Builder::new().prefix(&format!("{namespace}-")).suffix(".patch").tempfile_in(worktree.repo.git_dir()).map_err(GitError::io("creating the patch"))?;
        Ok(Self { worktree, namespace, file })
    }

    pub fn retain(self) -> Result<PatchOutcome, GitError> {
        self.process(|patch| Ok(PatchOutcome::Kept { files: paths(&patch.run(["--numstat", "-z"])?).map(BString::from).collect(), patch: patch.file.path().to_owned() }))
    }

    pub fn apply(self) -> Result<PatchOutcome, GitError> {
        self.process(|patch| {
            let _lock = patch.worktree.lock(patch.namespace)?;
            match attempt(patch.run(["--numstat", "-z", "--apply"]))? {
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
        let forward = self.run(["--numstat", "-z"])?;
        let reversed = self.run(["--numstat", "-z", "--reverse"])?;
        let outcomes = paths(&forward).zip(paths(&reversed).rev()).map(|(path, reverse)| {
            let include = OsStr::new("--include");
            let applied = attempt(self.run([include, &literal(path)?]))?;
            let reverse_check = || attempt(self.run([OsStr::new("--check"), OsStr::new("--reverse"), include, &literal(reverse)?]));
            let refused = applied.break_value().map(|reason| reverse_check().map(|check| check.is_break().then_some(reason))).transpose()?.flatten();
            Ok::<_, GitError>((BString::from(path), refused))
        });
        let (applied, (files, reasons)): (Vec<_>, (Vec<_>, Vec<_>)) = outcomes.process_results(|results| {
            results.partition_map(|(name, refused)| match refused {
                None => Left(name),
                Some(reason) => Right((name, reason)),
            })
        })?;
        Ok(match &files {
            [] => PatchOutcome::Applied { files: applied },
            _ => PatchOutcome::Conflict { files, applied, patch: self.file.path().to_owned(), reason: reasons.join("\n") },
        })
    }

    fn run(&self, options: impl IntoIterator<Item = impl AsRef<OsStr>>) -> Result<Vec<u8>, GitError> { run(git(self.worktree, &["apply"]).args(options).arg("--").arg(self.file.path())) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn paths(listed: &[u8]) -> impl DoubleEndedIterator<Item = &[u8]> { listed.split(|&byte| byte == 0).filter_map(|entry| entry.splitn(3, |&byte| byte == b'\t').nth(2)) }

fn literal(path: &[u8]) -> Result<OsString, GitError> {
    let escaped: Vec<_> = path.iter().copied().flat_map(|byte| core::iter::chain(matches!(byte, b'\\' | b'[' | b'*' | b'?').then_some(b'\\'), [byte])).collect();
    Ok(gix_path::from_bstring(escaped)?.into_os_string())
}
