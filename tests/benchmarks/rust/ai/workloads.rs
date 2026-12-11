use core::num::{ParseIntError, TryFromIntError};
use core::time::Duration;
use std::io;
use std::path::Path;

use rasm_bench::{BenchError, digest_chunks};
use rasm_mcp::McpError;
use serde::Deserialize;
use serde::de::{DeserializeOwned, IgnoredAny};
use tokio::runtime::Builder;
use tokio::task::JoinError;
use tokio::time;
use xxhash_rust::xxh3::xxh3_64;

use self::http::Method;

// --- [TYPES] ----------------------------------------------------------------------------

pub(crate) type Outcome<T> = Result<T, AiBenchError>;

#[derive(Debug, Clone, Copy)]
pub(crate) enum Contention {
    Idle,
    Busy,
}

// --- [CONSTANTS] ------------------------------------------------------------------------

const TRAFFIC_TIMEOUT: Duration = Duration::from_secs(120);
const WORKERS: usize = 4;

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct RpcMessage<T> {
    jsonrpc: String,
    id: Option<usize>,
    result: Option<T>,
    error: Option<IgnoredAny>,
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum Case {
    Mcp { method: Method, clients: usize, bytes: usize, contention: Contention },
    Muxer { upstreams: usize },
    Derang { calls: usize },
}

impl Case {
    pub(crate) fn all() -> impl Iterator<Item = Self> {
        let mcp = [Method::Echo, Method::Resource].into_iter().flat_map(|method| {
            [(1, Contention::Idle), (64, Contention::Idle), (64, Contention::Busy)]
                .into_iter()
                .flat_map(move |(clients, contention)| [1024, 1024 * 1024].into_iter().map(move |bytes| Self::Mcp { method, clients, bytes, contention }))
        });
        let muxer = [1, 16].into_iter().map(|upstreams| Self::Muxer { upstreams });
        let derang = [100, 1000].into_iter().map(|calls| Self::Derang { calls });
        mcp.chain(muxer).chain(derang)
    }

    #[must_use]
    pub(crate) fn name(self) -> String {
        match self {
            Self::Mcp { method, clients, bytes, contention } => {
                let suffix = match contention {
                    Contention::Idle => "",
                    Contention::Busy => "/busy",
                };
                format!("mcp/{}/{clients}-clients/{bytes}-bytes{suffix}", method.name())
            }
            Self::Muxer { upstreams } => {
                format!("muxer/driver/{upstreams}-upstreams/{}-calls", relay::CALLS)
            }
            Self::Derang { calls } => format!("derang/driver/{calls}-calls"),
        }
    }

    #[must_use]
    pub(crate) fn expected(self) -> u64 {
        match self {
            Self::Mcp { method: Method::Echo, clients, bytes, .. } => ordered_digest((0..clients).map(|id| xxh3_64(http::payload(bytes, Some(id)).as_bytes()))),
            Self::Mcp { method: Method::Resource, clients, bytes, .. } => ordered_digest(core::iter::repeat_n(xxh3_64(http::payload(bytes, None).as_bytes()), clients)),
            Self::Muxer { upstreams } => relay::expected(upstreams),
            Self::Derang { calls } => debugger::expected(calls),
        }
    }

    pub(crate) fn run(self, echo_executable: &str, scratch: &Path) -> Outcome<u64> {
        Builder::new_multi_thread().worker_threads(WORKERS).enable_all().build()?.block_on(async {
            match self {
                Self::Mcp { method, clients, bytes, contention } => time::timeout(TRAFFIC_TIMEOUT, http::loopback(method, clients, bytes, contention)).await?,
                Self::Muxer { upstreams } => relay::run(echo_executable, scratch, upstreams).await,
                Self::Derang { calls } => debugger::run(scratch, calls).await,
            }
        })
    }
}

// --- [ERRORS] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum AiBenchError {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Bench(#[from] BenchError),
    #[error(transparent)]
    Mcp(#[from] McpError),
    #[error(transparent)]
    Http(#[from] reqwest::Error),
    #[error(transparent)]
    Url(#[from] url::ParseError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    JsonPath(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error(transparent)]
    Timeout(#[from] time::error::Elapsed),
    #[error(transparent)]
    Join(#[from] JoinError),
    #[error(transparent)]
    Int(#[from] TryFromIntError),
    #[error(transparent)]
    ParseInt(#[from] ParseIntError),
    #[cfg(unix)]
    #[error(transparent)]
    Signal(#[from] nix::errno::Errno),
    #[error("workload and child cleanup failed")]
    Cleanup {
        #[source]
        error: Box<Self>,
        cleanup: Box<Self>,
    },
}

// --- [OPERATIONS] -----------------------------------------------------------------------

fn require<M>(condition: bool, message: impl FnOnce() -> M) -> Outcome<()>
where M: Into<String> {
    condition.then_some(()).ok_or_else(|| io::Error::other(message().into()).into())
}

fn decode<T>(body: &[u8]) -> Outcome<T>
where T: DeserializeOwned {
    let mut decoder = serde_json::Deserializer::from_slice(body);
    let value = serde_path_to_error::deserialize(&mut decoder)?;
    decoder.end()?;
    Ok(value)
}

fn settled<T>(result: Result<Outcome<T>, time::error::Elapsed>, cleanup: Outcome<()>) -> Outcome<T> {
    let measured = result.map_err(AiBenchError::from).and_then(core::convert::identity);
    match (measured, cleanup) {
        (Ok(digest), Ok(())) => Ok(digest),
        (Err(error), Ok(())) | (Ok(_), Err(error)) => Err(error),
        (Err(error), Err(cleanup)) => Err(AiBenchError::Cleanup { error: Box::new(error), cleanup: Box::new(cleanup) }),
    }
}

fn ordered_digest(hashes: impl IntoIterator<Item = u64>) -> u64 { digest_chunks((0_u64..).zip(hashes).flat_map(|(id, value)| [id.to_le_bytes(), value.to_le_bytes()])) }

// --- [COMPOSITION] ----------------------------------------------------------------------

mod debugger;
mod http;
pub(crate) mod relay;
