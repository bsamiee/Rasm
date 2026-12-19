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

use crate::command::LaunchError;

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
#[serde(tag = "_tag")]
pub(super) enum Cause {
    #[error("launch failed: {}", Report::new(reason))]
    Launch {
        #[serde(serialize_with = "reported")]
        #[source]
        reason: LaunchError,
    },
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
    #[error("{status}{}", fmt::from_fn(|formatter| match stderr.as_slice() {
        [] => Ok(()),
        [line] => write!(formatter, "\nstderr: {line}"),
        lines => {
            formatter.write_str("\nstderr:")?;
            lines.iter().try_for_each(|line| write!(formatter, "\n  {line}"))
        }
    }))]
    Exited { status: String, stderr: Vec<Box<str>> },
}

#[derive(Debug, Serialize, thiserror::Error)]
#[serde(tag = "_tag")]
pub(super) enum ProxyError<'cause> {
    #[error("{method} unrouted: {reason}")]
    Unrouted { method: String, reason: RouteRefusal },
    #[error("{outage}{}", fmt::from_fn(|formatter| match cause { [] => Ok(()), _ => write!(formatter, ": {}", cause.iter().format(", ")) }))]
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
            Self::Unavailable { outage: Outage::Down, .. } | Self::Unrouted { reason: RouteRefusal::CallerAmbiguous, .. } => Some(Next::Retry),
            Self::Unavailable { outage: Outage::Dropped, .. } | Self::Unrouted { reason: RouteRefusal::Idle | RouteRefusal::InputRequired, .. } => None,
        }
    }

    fn code(&self) -> ErrorCode {
        match self {
            Self::Unrouted { .. } => ErrorCode::METHOD_NOT_FOUND,
            Self::Unavailable { .. } => ErrorCode::INTERNAL_ERROR,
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
