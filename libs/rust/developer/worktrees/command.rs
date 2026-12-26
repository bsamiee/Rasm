use std::path::Path;
use std::process::{Command, Output, Stdio};

use itertools::Itertools as _;
use rasm_processes::output_with_input;

use crate::GitError;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn command(root: &Path, args: &[&str]) -> Command {
    let mut command = Command::new("git");
    command.args(args).current_dir(root);
    command
}

pub(super) fn capture(command: &mut Command, input: &[u8], stdout: Stdio) -> Result<Output, GitError> { output_with_input(command, stdout, input).map_err(GitError::io("running git")) }

pub(crate) fn run(mut command: Command, input: &[u8], stdout: Stdio) -> Result<Vec<u8>, GitError> {
    let Output { status, stdout, stderr } = capture(&mut command, input, stdout)?;
    status.success().then_some(stdout).ok_or_else(|| GitError::Rejected { command: command.get_args().map(|arg| arg.to_string_lossy()).join(" "), status, stderr: text(&stderr) })
}

pub(crate) fn read_text(root: &Path, args: &[&str]) -> Result<Option<String>, GitError> {
    capture(&mut command(root, args), &[], Stdio::piped()).map(|output| output.status.success().then(|| text(&output.stdout)))
}

pub(crate) fn text(bytes: &[u8]) -> String { String::from_utf8_lossy(bytes).trim().to_owned() }
