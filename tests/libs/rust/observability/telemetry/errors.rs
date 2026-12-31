use core::panic::Location;
use std::io;

use opentelemetry_sdk::error::OTelSdkError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Io(io::Error),
    Sdk(OTelSdkError),
    Hex(core::num::ParseIntError),
    Json(serde_json::Error),
    Clap(clap::Error),
    Sysinfo(sysinfo::Error),

    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
