use core::ops::ControlFlow;
use std::process::{Command, Output, Stdio};

use itertools::Itertools as _;
use rasm_processes::output_with_input;

use crate::{GitError, Worktree};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn git(worktree: &Worktree, args: &[&str]) -> Command {
    let mut command = Command::new("git");
    command.current_dir(&worktree.root).env("GIT_DIR", worktree.repo.git_dir()).env("GIT_WORK_TREE", &worktree.root).env("GIT_INDEX_FILE", &worktree.index).args(args);
    command
}

pub(super) fn run(command: &mut Command) -> Result<Vec<u8>, GitError> { pipe(command, &[], Stdio::piped()) }

pub(super) fn attempt(output: Result<Vec<u8>, GitError>) -> Result<ControlFlow<String, Vec<u8>>, GitError> {
    match output {
        Ok(bytes) => Ok(ControlFlow::Continue(bytes)),
        Err(GitError::Rejected { command, status, stderr }) => match status.code() {
            Some(1) => Ok(ControlFlow::Break(stderr)),
            _ => Err(GitError::Rejected { command, status, stderr }),
        },
        Err(error @ (GitError::NoWorktree(_) | GitError::NoCommit { .. } | GitError::Io { .. } | GitError::Repository(_))) => Err(error),
    }
}

pub(super) fn pipe(command: &mut Command, input: &[u8], target: Stdio) -> Result<Vec<u8>, GitError> {
    let Output { status, stdout, stderr } = output_with_input(command, target, input).map_err(GitError::io("running git"))?;
    status.success().then_some(stdout).ok_or_else(|| GitError::Rejected { command: command.get_args().map(|arg| arg.display()).join(" "), status, stderr: text(&stderr) })
}

pub(super) fn text(bytes: &[u8]) -> String { String::from_utf8_lossy(bytes).trim().to_owned() }
