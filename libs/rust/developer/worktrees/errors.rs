use std::io;
use std::path::PathBuf;
use std::process::ExitStatus;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum GitError {
    #[error("{} has no commit yet", .0.display())]
    NoCommit(PathBuf),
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
