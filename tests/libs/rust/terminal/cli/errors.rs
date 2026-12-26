use std::io;
use std::process::Output;

use tokio::time::error::Elapsed;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(crate) enum Failure {
    Io(io::Error),
    Timeout(Elapsed),
    Csv(csv::Error),
    JsonField(serde_path_to_error::Error<serde_json::Error>),
    Json(serde_json::Error),
    Toml(toml::de::Error),
    Utf8(core::str::Utf8Error),

    #[cfg(unix)]
    Signal(nix::errno::Errno),

    #[display("fixture failed: {_0:?}")]
    Exited(#[error(not(source))] Output),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static core::panic::Location<'static>),
}
