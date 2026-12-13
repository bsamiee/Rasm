use std::io;

use nonempty_collections::NEVec;
use rasm_http::HttpError;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Authority(#[from] http::uri::InvalidUri),
    #[error(transparent)]
    Http(#[from] HttpError),
    #[error(transparent)]
    Receive(#[from] tokio::sync::oneshot::error::RecvError),
    #[error(transparent)]
    Signal(#[from] tokio::sync::mpsc::error::SendError<()>),
    #[error(transparent)]
    Request(#[from] hyper_util::client::legacy::Error),
    #[error(transparent)]
    Body(#[from] hyper::Error),
    #[error(transparent)]
    Elapsed(#[from] tokio::time::error::Elapsed),
    #[error("multiple failures: {0:?}")]
    Many(NEVec<Self>),
}

impl From<NEVec<Self>> for Failure {
    fn from(value: NEVec<Self>) -> Self { Self::Many(value) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod bind;
mod serve;
