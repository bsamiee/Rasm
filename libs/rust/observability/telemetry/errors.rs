use std::io;

use nonempty_collections::NEVec;
use opentelemetry_otlp::ExporterBuildError;
use opentelemetry_sdk::error::OTelSdkError;
#[cfg(feature = "process")]
use tracing::subscriber::SetGlobalDefaultError;
#[cfg(feature = "process")]
use tracing_subscriber::{filter::ParseError, reload};

use crate::export::Signal;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum ObservabilityError {
    #[error("cannot build OTLP {signal} exporter")]
    Exporter { signal: Signal, source: ExporterBuildError },
    #[error("cannot start a thread to shut down {signal}")]
    Thread { signal: Signal, source: io::Error },
    #[error("cannot shut down {signal}")]
    Provider { signal: Signal, source: OTelSdkError },

    #[cfg(feature = "process")]
    #[error("cannot filter scope {scope}")]
    Scope { scope: &'static str, source: ParseError },
    #[cfg(feature = "process")]
    #[error(transparent)]
    Reload(#[from] reload::Error),
    #[cfg(feature = "process")]
    #[error("cannot install tracing subscriber, one is installed")]
    Dispatch(#[source] SetGlobalDefaultError),
    #[cfg(feature = "process")]
    #[error("cannot forward log records, a logger is installed")]
    Forward(#[source] log::SetLoggerError),
    #[cfg(feature = "process")]
    #[error("log target `file` has no folder, pass a log folder")]
    Folder,
}

impl From<ObservabilityError> for NEVec<ObservabilityError> {
    fn from(value: ObservabilityError) -> Self { Self::new(value) }
}

impl From<ObservabilityError> for sysexits::ExitCode {
    fn from(value: ObservabilityError) -> Self {
        match value {
            ObservabilityError::Exporter { source: ExporterBuildError::InvalidConfiguration(_), .. } => Self::Config,
            ObservabilityError::Exporter { source: ExporterBuildError::InternalFailure(_), .. } | ObservabilityError::Provider { source: OTelSdkError::AlreadyShutdown, .. } => Self::Software,
            ObservabilityError::Thread { source, .. } => source.into(),
            ObservabilityError::Provider { source: OTelSdkError::Timeout(_), .. } => Self::TempFail,
            ObservabilityError::Provider { source: OTelSdkError::InternalFailure(_), .. } => Self::Unavailable,
            #[cfg(feature = "process")]
            ObservabilityError::Scope { .. } | ObservabilityError::Reload(_) | ObservabilityError::Dispatch(_) | ObservabilityError::Forward(_) => Self::Software,
            #[cfg(feature = "process")]
            ObservabilityError::Folder => Self::Config,
        }
    }
}
