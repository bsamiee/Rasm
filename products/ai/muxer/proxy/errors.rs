use core::error::Error;
use core::fmt;
use std::error::Report;
use std::sync::Arc;

use itertools::{Either, Itertools as _};
use rasm_mcp::errors::{Next, Remedy};
use rmcp::model::ErrorCode;
use rmcp::service::ClientInitializeError;
use rmcp::transport::DynamicTransportError;
use serde::{Serialize, Serializer};
use tokio::time;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Serialize, derive_more::Display, derive_more::Error)]
#[display(rename_all = "kebab-case")]
#[serde(rename_all = "kebab-case")]
pub(super) enum RouteRefusal {
    Idle,
    CallerAmbiguous,
    InputRequired,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Serialize, thiserror::Error)]
#[error("{status}{}", fmt::from_fn(|formatter| match stderr {
    deref!([]) => Ok(()),
    deref!([line]) => write!(formatter, "\nstderr: {line}"),
    lines => {
        formatter.write_str("\nstderr:")?;
        lines.iter().try_for_each(|line| write!(formatter, "\n  {line}"))
    }
}))]
pub(super) struct Exit {
    pub(super) status: Box<str>,
    pub(super) stderr: Vec<Box<str>>,
}

#[derive(Debug, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
pub(super) enum Cause {
    #[error("handshake refused: {}", Report::new(reason))]
    Handshake {
        #[serde(serialize_with = "reported")]
        reason: Box<Either<time::error::Elapsed, ClientInitializeError>>,
    },
    #[error("unresponsive")]
    Unresponsive,
    #[error("transport failed: {}", Report::new(reason))]
    Transport {
        #[serde(serialize_with = "reported")]
        reason: Arc<DynamicTransportError>,
    },
    #[error(transparent)]
    Exited(Exit),
}

#[derive(Debug, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
pub(super) enum ProxyError<'cause> {
    #[error("server connection lost")]
    Lost,
    #[error("{method} unrouted: {reason}")]
    Unrouted { method: String, reason: RouteRefusal },
    #[error("{outage}: {}", cause.iter().format(", "))]
    #[serde(untagged)]
    Unavailable {
        #[serde(rename = "_tag")]
        outage: Outage,
        cause: &'cause [Cause],
    },
}

#[derive(Debug, Serialize, derive_more::Display)]
pub(super) enum Outage {
    #[display("server down")]
    Down,
    #[display("server down after queuing the call")]
    Dropped,
}

impl Remedy for ProxyError<'_> {
    fn next(&self) -> Option<Next> {
        match self {
            Self::Unavailable { .. } | Self::Lost | Self::Unrouted { reason: RouteRefusal::CallerAmbiguous, .. } => Some(Next::Retry),
            Self::Unrouted { reason: RouteRefusal::Idle | RouteRefusal::InputRequired, .. } => None,
        }
    }

    fn code(&self) -> ErrorCode {
        match self {
            Self::Unrouted { .. } => ErrorCode::METHOD_NOT_FOUND,
            Self::Unavailable { .. } | Self::Lost => ErrorCode::INTERNAL_ERROR,
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn reported<E, S>(error: &E, serializer: S) -> Result<S::Ok, S::Error>
where
    E: Error,
    S: Serializer,
{
    serializer.collect_str(&Report::new(error))
}
