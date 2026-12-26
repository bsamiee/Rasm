use std::io;
use std::path::PathBuf;
use std::process::ExitStatus;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum GitError {
    #[error("{} is not inside a Git working tree", .0.display())]
    NoWorktree(PathBuf),
    #[error("{} has no commit yet; commit once before syncing", .0.display())]
    NoCommit(PathBuf),
    #[error("{operation} failed")]
    Io { operation: String, source: io::Error },
    #[error("git {command} failed ({status}): {stderr}")]
    Rejected { command: String, status: ExitStatus, stderr: String },
}

impl GitError {
    pub(crate) fn io(operation: impl Into<String>) -> impl FnOnce(io::Error) -> Self {
        let operation = operation.into();
        move |source| Self::Io { operation, source }
    }
}
