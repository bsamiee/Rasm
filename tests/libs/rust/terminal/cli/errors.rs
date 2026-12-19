use std::io;
use std::process::Output;

use nonempty_collections::NEVec;
use rasm_cli::settings::LoadError;
use tokio::time::error::Elapsed;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(crate) enum Failure {
    Io(io::Error),
    Timeout(Elapsed),
    Process(rasm_cli::process::ProgramError),
    Number(core::num::ParseIntError),
    Csv(csv::Error),
    JsonField(serde_path_to_error::Error<serde_json::Error>),
    Json(serde_json::Error),
    Toml(toml::de::Error),
    Utf8(core::str::Utf8Error),
    #[cfg(unix)]
    Signal(nix::errno::Errno),
    #[display("settings refused: {_0:?}")]
    Refused(#[error(not(source))] NEVec<LoadError>),
    Decode(LoadError),
    #[display("unexpectedly decoded out-of-range ports: {_0:?}")]
    Accepted(#[error(not(source))] Vec<u16>),
    #[display("fixture failed: {_0:?}")]
    Exited(#[error(not(source))] Output),
    #[cfg(any(target_vendor = "apple", target_os = "linux"))]
    #[display("peer reported {found} process IDs, expected two")]
    Pids {
        found: usize,
    },
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static core::panic::Location<'static>),
}
