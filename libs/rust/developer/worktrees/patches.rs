use std::ffi::{OsStr, OsString};
use std::io::{self, Write as _};
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};

use bstr::ByteSlice as _;
use tempfile::{Builder, NamedTempFile};

use crate::command::{capture, command, run, text};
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

pub(super) struct Patch<'worktree> {
    worktree: &'worktree Worktree,
    file: NamedTempFile,
}

impl<'worktree> Patch<'worktree> {
    pub(super) fn store(worktree: &'worktree Worktree, namespace: &str, bytes: &[u8]) -> Result<Self, GitError> {
        let mut file = Builder::new().prefix(&format!("{namespace}-pullback-")).suffix(".patch").tempfile_in(&worktree.git_dir).map_err(GitError::io(WRITE))?;
        file.write_all(bytes).map_err(GitError::io(WRITE))?;
        Ok(Self { worktree, file })
    }

    pub(super) fn numstat(&self, reversed: bool) -> Result<Vec<u8>, GitError> {
        let options = ["--numstat", "-z"].into_iter().chain(reversed.then_some("-R"));
        run(self.command(options), &[], Stdio::piped())
    }

    pub(super) fn apply(&self, options: &[&OsStr]) -> Result<Output, GitError> { capture(&mut self.command(options), &[], Stdio::piped()) }

    pub(super) fn refusal(&self, path: &[u8], reverse: &[u8]) -> Result<Option<String>, GitError> {
        let attempt = self.apply(&[&including(path)])?;
        let present = attempt.status.success() || self.apply(&[OsStr::new("--check"), OsStr::new("-R"), &including(reverse)])?.status.success();
        Ok((!present).then(|| text(&attempt.stderr)))
    }

    pub(super) fn keep(self) -> Result<PathBuf, GitError> { self.file.into_temp_path().keep().map_err(io::Error::from).map_err(GitError::io(WRITE)) }

    fn command(&self, options: impl IntoIterator<Item = impl AsRef<OsStr>>) -> Command {
        let mut command = command(&self.worktree.root, &["apply"]);
        command.args(options).arg("--").arg(self.file.path());
        command
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn patch_paths(listed: &[u8]) -> impl DoubleEndedIterator<Item = &[u8]> { listed.split(|byte| *byte == 0).filter_map(|entry| entry.splitn(3, |byte| *byte == b'\t').nth(2)) }

fn including(path: &[u8]) -> OsString {
    let escaped = path.iter().copied().flat_map(|byte| matches!(byte, b'\\' | b'[' | b'*' | b'?').then_some(b'\\').into_iter().chain([byte]));
    b"--include=".iter().copied().chain(escaped).collect::<Vec<_>>().to_os_str_lossy().into_owned()
}
