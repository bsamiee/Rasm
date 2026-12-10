#![feature(default_field_values)]

use core::error::Error;
use core::time::Duration;
use std::io;
use std::path::Path;

use criterion::{Criterion, Throughput};
use rasm_bench::{Xxh3, assert_digest, digest, must};
use serde_json::Value;
use tokio::runtime::Builder;
use tokio::time;

// --- [TYPES] ----------------------------------------------------------------------------

type Outcome<T> = Result<T, Box<dyn Error + Send + Sync>>;

#[derive(Debug, Clone, Copy)]
pub enum Case {
    Mcp { method: Method, clients: usize, bytes: usize },
    Muxer { upstreams: usize },
    Derang { calls: usize },
}

// --- [CONSTANTS] ------------------------------------------------------------------------

pub(crate) const TRAFFIC_TIMEOUT: Duration = Duration::from_secs(120);

// --- [OPERATIONS] -----------------------------------------------------------------------

impl Case {
    pub fn mcp() -> impl Iterator<Item = Self> {
        [Method::Echo, Method::Resource]
            .into_iter()
            .flat_map(|method| [1, 64].into_iter().flat_map(move |clients| [1024, 1024 * 1024].into_iter().map(move |bytes| Self::Mcp { method, clients, bytes })))
    }

    pub fn muxer() -> impl Iterator<Item = Self> { [1, 16].into_iter().map(|upstreams| Self::Muxer { upstreams }) }

    pub fn derang() -> impl Iterator<Item = Self> { [100, 1000].into_iter().map(|calls| Self::Derang { calls }) }

    pub fn all() -> impl Iterator<Item = Self> { Self::mcp().chain(Self::muxer()).chain(Self::derang()) }

    #[must_use]
    pub fn name(self) -> String {
        match self {
            Self::Mcp { method, clients, bytes } => format!("mcp/{}/{clients}-clients/{bytes}-bytes", method.name()),
            Self::Muxer { upstreams } => format!("muxer/driver/{upstreams}-upstreams/1000-calls"),
            Self::Derang { calls } => format!("derang/driver/{calls}-calls"),
        }
    }

    #[must_use]
    pub fn expected(self) -> u64 {
        match self {
            Self::Mcp { clients, bytes, .. } => ordered_digest(vec![digest(http::payload(bytes).as_bytes()); clients]),
            Self::Muxer { upstreams } => relay::expected(upstreams),
            Self::Derang { calls } => debugger::expected(calls),
        }
    }

    const fn calls(self) -> usize {
        match self {
            Self::Mcp { clients, .. } => clients,
            Self::Muxer { .. } => relay::CALLS,
            Self::Derang { calls } => calls,
        }
    }

    pub fn run(self, echo_executable: &str, scratch: &Path) -> Outcome<u64> {
        Builder::new_multi_thread().worker_threads(4).enable_all().build()?.block_on(async {
            match self {
                Self::Mcp { method, clients, bytes } => time::timeout(TRAFFIC_TIMEOUT, http::loopback(method, clients, bytes)).await?,
                Self::Muxer { upstreams } => relay::run(echo_executable, scratch, upstreams).await,
                Self::Derang { calls } => debugger::run(scratch, calls).await,
            }
        })
    }
}

fn require<M: Into<String>>(condition: bool, message: impl FnOnce() -> M) -> Outcome<()> { condition.then_some(()).ok_or_else(|| io::Error::other(message().into()).into()) }

fn decode(body: &[u8]) -> Outcome<Value> {
    let mut decoder = serde_json::Deserializer::from_slice(body);
    let decoded = serde_path_to_error::deserialize(&mut decoder)?;
    decoder.end()?;
    Ok(decoded)
}

fn settled<T>(result: Result<Outcome<T>, time::error::Elapsed>, cleanup: Outcome<()>) -> Outcome<T> {
    let measured = result.map_err(|error| -> Box<dyn Error + Send + Sync> { error.into() }).and_then(core::convert::identity);
    match (measured, cleanup) {
        (Ok(digest), Ok(())) => Ok(digest),
        (Err(error), Ok(())) | (Ok(_), Err(error)) => Err(error),
        (Err(error), Err(cleanup)) => Err(io::Error::other(format!("{error}; child cleanup failed: {cleanup}")).into()),
    }
}

fn ordered_digest(hashes: Vec<u64>) -> u64 {
    let mut state = Xxh3::new();
    for (id, value) in hashes.into_iter().enumerate() {
        state.update(&id.to_le_bytes());
        state.update(&value.to_le_bytes());
    }
    state.digest()
}

pub fn timing(criterion: &mut Criterion, cases: impl Iterator<Item = Case>, echo_executable: &str, scratch: &Path) {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    for case in cases {
        let expected = case.expected();
        let name = case.name();
        let (domain, id) = must(name.split_once('/').ok_or_else(|| io::Error::other("benchmark name has no domain")));
        let mut verified = false;
        criterion.benchmark_group(domain).throughput(Throughput::Elements(must(u64::try_from(case.calls())))).bench_function(id, |bencher| {
            if !verified {
                must(assert_digest(expected, must(case.run(echo_executable, scratch))));
                verified = true;
            }
            bencher.iter(|| {
                let actual = must(case.run(echo_executable, scratch));
                must(assert_digest(expected, actual));
                std::hint::black_box(actual)
            })
        });
    }
}

// --- [COMPOSITION] ----------------------------------------------------------------------

mod debugger;
mod http;
mod relay;
mod server;

// --- [EXPORTS] --------------------------------------------------------------------------

pub use http::Method;
pub use server::serve_echo;
