use core::num::ParseIntError;
use std::io;
use std::process::ExitStatus;

use nonempty_collections::NEVec;
use rmcp::model::CallToolResult;
use rmcp::service::{ClientInitializeError, ServiceError};
use tokio::{task, time};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum TestError {
    Io(io::Error),
    Reqwest(reqwest::Error),
    Json(serde_path_to_error::Error<serde_json::Error>),
    Url(url::ParseError),
    Service(ServiceError),
    Initialize(Box<ClientInitializeError>),
    ParsePid(ParseIntError),
    Elapsed(time::error::Elapsed),
    Task(task::JoinError),
    Sysinfo(sysinfo::Error),
    #[cfg(unix)]
    Errno(nix::errno::Errno),

    #[display("daemon exited with {_0}")]
    Exited(#[error(not(source))] ExitStatus),
    #[display("expected a single text response from {tool}, received {result:?}")]
    Tool {
        tool: &'static str,
        result: Box<CallToolResult>,
    },
    #[display("expected one server with {expected} active calls, observed {active:?}")]
    Calls {
        expected: usize,
        active: Vec<usize>,
    },

    #[display("multiple failures: {_0:?}")]
    Many(#[error(not(source))] NEVec<Self>),
}
