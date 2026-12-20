use core::num::NonZero;
use core::str::{self, Utf8Error};
use core::time::Duration;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::error::Report;
use std::ffi::OsStr;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use axum::extract::Request;
use axum::response::{IntoResponse, Response};
use clap::{Args, Parser};
use file_id::FileId;
use http::uri::Authority;
use http::{HeaderName, StatusCode};
use jiff::Timestamp;
use jiff::fmt::friendly::{SpanParser, SpanPrinter};
use percent_encoding::percent_decode_str;
use rasm_cli::process::{Group, ProgramError};
use serde::Serialize;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::task;
use tokio::time::{self, Instant};

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTORY: HeaderName = HeaderName::from_static("mcp-muxer-directory");
pub(crate) const GRACE: Duration = Duration::from_millis(500);

pub(crate) const PORT: u16 = 7492;
const IDLE_RATIO: u32 = 300;
const IDLE_FLOOR: Duration = Duration::from_mins(1);
const IDLE_CEILING: Duration = Duration::from_hours(2);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(version, about, long_about = None)]
#[command(after_help = format!("A request path names the program and its arguments, one percent-encoded segment each, and its query names each variable the server receives.\n\
Requests with the same program, arguments, variables and working directory share one server process.\n\
For servers that load a checkout, send its absolute path in {DIRECTORY} on every request, starting with initialization. Omit it to run in the home folder.\n\
A server starts on the first request it gets, in the variables a login of the user's account yields under the declared ones.\n\
After a server update, new calls use its replacement. Accepted calls finish on the old process. When the daemon changes, it exits so the service manager can restart it.\n\
GET / prints the daemon state as JSON."))]
pub(crate) struct Cli {
    #[arg(long, value_name = "HOST[:PORT]", default_value_t = Authority::from_static("127.0.0.1"), help = format!("Address the daemon listens on, port {PORT} unless stated"))]
    pub(crate) listen: Authority,
    #[command(flatten)]
    pub(crate) timeouts: Timeouts,
}

#[derive(Debug, Clone, Copy, Args)]
pub(crate) struct Timeouts {
    #[arg(long, value_name = "DURATION", value_parser = Self::duration, default_value = "5m", help = "Time allowed for login, launching the server, and MCP initialization")]
    pub(crate) startup_timeout: Duration,
    #[arg(long, value_name = "DURATION", value_parser = Self::duration)]
    #[arg(help = format!(
        "Time a server stays up after its last call, default {IDLE_RATIO} times its start cost between {} and {}",
        SpanPrinter::new().unsigned_duration_to_string(&IDLE_FLOOR),
        SpanPrinter::new().unsigned_duration_to_string(&IDLE_CEILING),
    ))]
    idle: Option<Duration>,
}

impl Timeouts {
    fn duration(text: &str) -> Result<Duration, jiff::Error> { SpanParser::new().parse_unsigned_duration(text) }

    pub(crate) fn linger(self, cost: Duration) -> Duration { self.idle.unwrap_or_else(|| cost.saturating_mul(IDLE_RATIO).clamp(IDLE_FLOOR, IDLE_CEILING)) }
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub(crate) struct Binary {
    pub(crate) path: PathBuf,
    id: FileId,
    modified: Timestamp,
}

impl Binary {
    pub(crate) async fn read(path: PathBuf) -> io::Result<Self> { task::spawn_blocking(move || Self::identify(path)).await.map_err(io::Error::other)? }

    fn identify(path: PathBuf) -> io::Result<Self> {
        let metadata = fs_err::metadata(&path)?;
        let modified = Timestamp::try_from(metadata.modified()?).map_err(io::Error::other)?;
        let id = cfg_select! {
            unix => {{
                use std::os::unix::fs::MetadataExt as _;
                FileId::new_inode(metadata.dev(), metadata.ino())
            }}
            windows => file_id::get_file_id(&path)?,
        };
        Ok(Self { path, id, modified })
    }
}

#[derive(Debug, Clone, Default, Serialize)]
pub(crate) struct Launch {
    pub(crate) binary: Option<Arc<Binary>>,
    pub(crate) pid: Option<u32>,
    #[serde(skip)]
    pub(crate) search: Option<Arc<OsStr>>,
}

#[derive(Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
pub(crate) struct Command {
    pub(crate) program: PathBuf,
    arguments: Vec<String>,
    pub(crate) directory: Arc<Path>,
    #[serde(skip)]
    home: Arc<Path>,
    environment: BTreeMap<String, String>,
}

impl Command {
    pub(crate) fn from_request(request: &Request, home: &Arc<Path>) -> Result<Self, RequestError> {
        let mut segments = request.uri().path().split('/').filter(|segment| !segment.is_empty()).map(|segment| percent_decode_str(segment).decode_utf8().map_err(RequestError::Encoding));
        let program = PathBuf::from(segments.next().ok_or(RequestError::Program)??.as_ref());
        let directory = request.headers().get(DIRECTORY).map_or_else(
            || Ok(home.clone()),
            |value| {
                let text = str::from_utf8(value.as_bytes()).map_err(RequestError::Encoding)?;
                let path = Path::new(text);
                path.is_absolute().then(|| Arc::from(path)).ok_or_else(|| RequestError::Directory { value: text.to_owned() })
            },
        )?;
        Ok(Self {
            program,
            arguments: segments.map(|segment| segment.map(Cow::into_owned)).collect::<Result<_, _>>()?,
            directory,
            home: home.clone(),
            environment: request.uri().query().map_or_default(|query| form_urlencoded::parse(query.as_bytes()).into_owned().collect()),
        })
    }

    pub(crate) async fn locate(&self, search: Option<Arc<OsStr>>) -> Result<Binary, LaunchError> {
        let (program, directory) = (self.program.clone(), self.directory.clone());
        task::spawn_blocking(move || {
            let path = which::which_in(&program, search, directory).map_err(|source| LaunchError::Missing { program, source })?;
            Binary::identify(path).map_err(LaunchError::Program)
        })
        .await
        .map_err(io::Error::other)?
    }

    pub(crate) async fn spawn(
        &self,
        launch: &Mutex<Launch>,
        deadline: Instant,
    ) -> Result<(Group, impl AsyncRead + Send + Unpin + 'static + use<>, impl AsyncWrite + Send + Unpin + 'static + use<>), LaunchError> {
        const BUFFER: NonZero<usize> = NonZero::new(256 << 10).unwrap();
        let login = rasm_cli::process::environment::login(&self.directory, &self.home, deadline.saturating_duration_since(Instant::now()), GRACE).await?;
        let environment = login.iter().map(|(name, value)| (name.as_os_str(), value.as_os_str())).chain(self.environment.iter().map(|(name, value)| (OsStr::new(name), OsStr::new(value))));
        let search = environment
            .clone()
            .rfind(|&(name, _)| {
                cfg_select! {
                    windows => name.eq_ignore_ascii_case("PATH"),
                    _ => name == "PATH",
                }
            })
            .map(|(_, value)| Arc::from(value));
        let found = time::timeout_at(deadline, self.locate(search.clone())).await.map_err(io::Error::from).map_err(LaunchError::from).flatten().map(Arc::new);
        let binary = found.as_ref().ok().cloned();
        let spawned = found.and_then(|executable| {
            (deadline > Instant::now()).then_some(()).ok_or(io::Error::from(io::ErrorKind::TimedOut))?;
            let mut command = tokio::process::Command::new(&executable.path);
            command.args(&self.arguments).current_dir(&self.directory).env_clear().envs(environment).stderr(Stdio::piped());
            Group::connected(command, BUFFER, GRACE).map_err(LaunchError::from)
        });
        let pid = spawned.as_ref().ok().and_then(|(child, ..)| child.id());
        launch.set(Launch { binary, pid, search });
        spawned
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum RequestError {
    #[error("request path names no program")]
    Program,
    #[error("request path or {DIRECTORY} header is not UTF-8")]
    Encoding(#[from] Utf8Error),
    #[error("{DIRECTORY} requires an absolute directory, received {value:?}")]
    Directory { value: String },
}

impl IntoResponse for RequestError {
    fn into_response(self) -> Response { (StatusCode::BAD_REQUEST, Report::new(&self).to_string()).into_response() }
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum LaunchError {
    #[error("cannot find {} on PATH", program.display())]
    Missing { program: PathBuf, source: which::Error },
    #[error(transparent)]
    Program(#[from] io::Error),
    #[error(transparent)]
    Process(#[from] ProgramError),
}
