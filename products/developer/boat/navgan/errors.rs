use core::error::Error;
use core::fmt;
use std::error::Report;

use rasm_boat::ProviderError;
use rasm_worktrees::GitError;
use serde::Serialize;

use crate::commands::CommandError;
use crate::config::SettingsError;
use crate::pool::PoolError;
use crate::provider::ConnectionError;
use crate::runner::RouteError;
use crate::state::StateError;
use crate::transport::TransferError;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const EXIT_TOOL_FAILURE: u8 = 125;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::From)]
pub(crate) enum Failure {
    Command(CommandError),
    Connection(ConnectionError),
    Git(GitError),
    Pool(PoolError),
    Provider(ProviderError),
    Route(RouteError),
    Settings(SettingsError),
    State(StateError),
    Transfer(TransferError),
}

impl Failure {
    fn code(&self) -> &'static str {
        match self {
            Self::Command(error) => error.into(),
            Self::Connection(error) => error.into(),
            Self::Git(GitError::NoWorktree(_) | GitError::NoCommit { .. }) => "workspace",
            Self::Git(GitError::Io { .. }) => "io",
            Self::Git(GitError::Rejected { .. } | GitError::Repository(_)) => "sync_failed",
            Self::Pool(error) => error.into(),
            Self::Provider(error) => error.into(),
            Self::Route(error) => error.into(),
            Self::Settings(error) => error.into(),
            Self::State(error) => error.into(),
            Self::Transfer(error) => error.into(),
        }
    }
}

#[derive(Debug, Serialize, thiserror::Error)]
#[error("{message}")]
pub(crate) struct AppError {
    code: &'static str,
    message: String,
    #[serde(skip)]
    pub(crate) cause: Box<Failure>,
}

impl AppError {
    pub(crate) fn with_hint(self, hint: impl fmt::Display) -> Self { Self { message: format!("{}; {hint}", self.message), ..self } }

    pub(crate) const fn code(&self) -> &'static str { self.code }

    pub(crate) fn message(&self) -> &str { &self.message }
}

impl<E> From<E> for AppError
where E: Error + Into<Failure>
{
    fn from(value: E) -> Self {
        let message = Report::new(&value).to_string();
        let cause = Box::new(value.into());
        Self { code: cause.code(), message, cause }
    }
}
