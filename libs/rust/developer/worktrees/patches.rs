use std::ffi::{OsStr, OsString};
use std::io::{self, Write as _};
use std::path::PathBuf;
use std::process::Command;

use bstr::ByteSlice as _;
use itertools::Itertools as _;
use tempfile::{Builder, NamedTempFile};

use crate::command::{capture, git, run, text};
use crate::{GitError, Worktree};

// --- [VALUES] --------------------------------------------------------------------------

const WRITE: &str = "writing the patch";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, strum::IntoStaticStr)]
#[serde(tag = "status", rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub enum PatchOutcome {
    Applied {
        files: Vec<String>,
    },
    Conflict {
        files: Vec<String>,
        applied: Vec<String>,
        #[serde(rename = "patch")]
        kept: PathBuf,
        #[serde(skip)]
        reason: String,
    },
    Kept {
        files: Vec<String>,
        #[serde(rename = "patch")]
        kept: PathBuf,
    },
}

#[derive(Debug)]
pub struct Patch<'worktree> {
    worktree: &'worktree Worktree,
    namespace: &'worktree str,
    file: NamedTempFile,
}

impl<'worktree> Patch<'worktree> {
    pub fn store(worktree: &'worktree Worktree, namespace: &'worktree str, bytes: &[u8]) -> Result<Self, GitError> {
        let mut file = Builder::new().prefix(&format!("{namespace}-pullback-")).suffix(".patch").tempfile_in(&worktree.git_dir).map_err(GitError::io(WRITE))?;
        file.write_all(bytes).map_err(GitError::io(WRITE))?;
        Ok(Self { worktree, namespace, file })
    }

    pub fn retain(self) -> Result<PatchOutcome, GitError> {
        let files = names(&run(&mut self.command(["--numstat", "-z"]))?);
        Ok(PatchOutcome::Kept { files, kept: self.keep()? })
    }

    pub fn apply(self) -> Result<PatchOutcome, GitError> {
        let _lock = self.worktree.lock(self.namespace)?;
        let attempt = capture(&mut self.command(["--numstat", "-z", "--apply"]))?;
        match attempt.status.code() {
            Some(0) => Ok(PatchOutcome::Applied { files: names(&attempt.stdout) }),
            _ => self.apply_separately(),
        }
    }

    fn apply_separately(self) -> Result<PatchOutcome, GitError> {
        let forward = run(&mut self.command(["--numstat", "-z"]))?;
        let reversed = run(&mut self.command(["--numstat", "-z", "-R"]))?;
        let outcomes = paths(&forward).zip(paths(&reversed).rev()).map(|(path, reverse)| {
            let attempt = capture(&mut self.command([including(path)]))?;
            let present = attempt.status.success() || capture(&mut self.command([OsStr::new("--check"), OsStr::new("-R"), &including(reverse)]))?.status.success();
            let name = String::from_utf8_lossy(path).into_owned();
            Ok::<_, GitError>((name, (!present).then(|| text(&attempt.stderr))))
        });
        let (applied, (files, reasons)): (Vec<_>, (Vec<_>, Vec<_>)) = outcomes.process_results(|results| {
            results.partition_map(|(name, refusal)| match refusal {
                Some(reason) => itertools::Either::Right((name, reason)),
                None => itertools::Either::Left(name),
            })
        })?;
        match &files {
            [] => Ok(PatchOutcome::Applied { files: applied }),
            _ => Ok(PatchOutcome::Conflict { files, applied, kept: self.keep()?, reason: reasons.join("\n") }),
        }
    }

    fn keep(self) -> Result<PathBuf, GitError> { self.file.into_temp_path().keep().map_err(io::Error::from).map_err(GitError::io(WRITE)) }

    fn command(&self, options: impl IntoIterator<Item = impl AsRef<OsStr>>) -> Command {
        let mut command = git(&self.worktree.root, &["apply"]);
        command.args(options).arg("--").arg(self.file.path());
        command
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn paths(listed: &[u8]) -> impl DoubleEndedIterator<Item = &[u8]> { listed.split(|&byte| byte == 0).filter_map(|entry| entry.splitn(3, |&byte| byte == b'\t').nth(2)) }

fn names(listed: &[u8]) -> Vec<String> { paths(listed).map(|path| String::from_utf8_lossy(path).into_owned()).collect() }

fn including(path: &[u8]) -> OsString {
    let escaped = path.iter().copied().flat_map(|byte| core::iter::chain(matches!(byte, b'\\' | b'[' | b'*' | b'?').then_some(b'\\'), [byte]));
    b"--include=".iter().copied().chain(escaped).collect::<Vec<_>>().to_os_str_lossy().into_owned()
}
