use std::io;
use std::path::PathBuf;
use std::process::ExitStatus;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum GitError {
    #[error("{} is not inside a Git working tree", .0.display())]
    NoWorktree(PathBuf),
    #[error("{} has no commit yet: {stderr}", root.display())]
    NoCommit { root: PathBuf, stderr: String },
    #[error(transparent)]
    Repository(#[from] gix_error::Error),
    #[error("{operation} failed")]
    Io { operation: String, source: io::Error },
    #[error("git {command} failed ({status}): {stderr}")]
    Rejected { command: String, status: ExitStatus, stderr: String },
}

impl GitError {
    pub(crate) fn io(operation: impl Into<String>) -> impl FnOnce(io::Error) -> Self { move |source| Self::Io { operation: operation.into(), source } }
}
