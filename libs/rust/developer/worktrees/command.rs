use std::path::Path;
use std::process::{Command, Output, Stdio};

use itertools::Itertools as _;
use rasm_processes::output_with_input;

use crate::GitError;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn git(root: &Path, args: &[&str]) -> Command {
    let mut command = Command::new("git");
    command.current_dir(root).args(args);
    command
}

pub(super) fn capture(command: &mut Command) -> Result<Output, GitError> { command.output().map_err(GitError::io("running git")) }

pub(super) fn run(command: &mut Command) -> Result<Vec<u8>, GitError> { pipe(command, &[], Stdio::piped()) }

pub(super) fn pipe(command: &mut Command, input: &[u8], target: Stdio) -> Result<Vec<u8>, GitError> {
    let Output { status, stdout, stderr } = output_with_input(command, target, input).map_err(GitError::io("running git"))?;
    status.success().then_some(stdout).ok_or_else(|| GitError::Rejected { command: command.get_args().map(|arg| arg.display()).join(" "), status, stderr: text(&stderr) })
}

pub(super) fn query(root: &Path, args: &[&str]) -> Result<Option<String>, GitError> { capture(&mut git(root, args)).map(|output| output.status.success().then(|| text(&output.stdout))) }

pub(super) fn text(bytes: &[u8]) -> String { String::from_utf8_lossy(bytes).trim().to_owned() }
