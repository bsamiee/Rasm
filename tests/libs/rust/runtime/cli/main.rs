#![feature(deref_patterns)]

use std::io;
use std::process::Output;

use nonempty_collections::NEVec;
use rasm_cli::CommandError;
use tokio::time::error::Elapsed;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    Settings,
    Export,
    #[cfg(unix)]
    Stdout,
    #[cfg(unix)]
    Ready,
    #[cfg(unix)]
    Pid,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Timeout(#[from] Elapsed),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    JsonField(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Toml(#[from] toml::de::Error),
    #[error(transparent)]
    Utf8(#[from] core::str::Utf8Error),
    #[cfg(unix)]
    #[error(transparent)]
    Signal(#[from] nix::errno::Errno),
    #[error("settings refused: {0:?}")]
    Refused(NEVec<CommandError>),
    #[error("unexpectedly decoded out-of-range ports: {0:?}")]
    Accepted(Vec<u16>),
    #[error("fixture failed: {0:?}")]
    Exited(Output),
    #[error("fixture path is not UTF-8")]
    Path,
    #[error("expected a settings origin")]
    Origin,
    #[error("fixture {0:?} missing")]
    Missing(Missing),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod augmented;
mod lifecycle;
mod settings;
