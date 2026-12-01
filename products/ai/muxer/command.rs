use core::iter;
use core::str::Utf8Error;
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
use std::ffi::OsString;
use std::io;
#[cfg(unix)]
use std::os::unix::fs::MetadataExt as _;
#[cfg(windows)]
use std::os::windows::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::process::Stdio;

use futures::FutureExt as _;
use futures::future::{self, BoxFuture, Either, OptionFuture};
use http::request::Parts;
use jiff::Timestamp;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use percent_encoding::percent_decode_str;
use rasm_mcp::{Exit, Link};
use serde::Serialize;
use tokio::sync::{oneshot, watch};
use tokio::{task, time};
use tokio_util::sync::CancellationToken;
use tokio_util::task::AbortOnDropHandle;
use tracing::Instrument as _;

// --- [TYPES] ---------------------------------------------------------------------------

type FileId = cfg_select! {
    unix => { (u64, u64) }
    windows => { (Option<u32>, Option<u64>) }
};

pub(crate) type Started = BoxFuture<'static, Result<Link<rasm_process::Output, rasm_process::Input, BoxFuture<'static, Exit>>, Exit>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const DIRECTORY: &str = "mcp-muxer-directory";
const LOGIN: Duration = Duration::from_secs(10);
const GRACE: Duration = Duration::from_millis(500);
const BUFFER: usize = 256 << 10;
const TAIL: usize = 8;
const LINE: u64 = 4 << 10;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize)]
pub(crate) struct Command {
    pub(crate) program: PathBuf,
    pub(crate) arguments: Vec<String>,
    pub(crate) directory: PathBuf,
    pub(crate) environment: BTreeMap<String, String>,
}

impl Command {
    pub(crate) fn requested(parts: &Parts, home: &Path) -> Result<Self, RequestError> {
        let decoded = parts.uri.path().split('/').filter(|segment| !segment.is_empty()).map(|segment| percent_decode_str(segment).decode_utf8().map(String::from));
        let segments = decoded.collect::<Result<Vec<_>, _>>().map_err(|source| RequestError::Encoding { source })?;
        let [program, arguments @ ..] = segments.as_slice() else { return Err(RequestError::Program) };
        let environment = parts.uri.query().map_or_default(|query| form_urlencoded::parse(query.as_bytes()).into_owned().collect());
        let directory = match parts.headers.get(DIRECTORY).map(|value| value.to_str().map(Path::new)) {
            None => home.to_owned(),
            Some(Ok(stated)) if stated.is_absolute() => stated.to_owned(),
            Some(Ok(stated)) => return Err(RequestError::Directory { value: stated.display().to_string() }),
            Some(Err(_)) => return Err(RequestError::Directory { value: String::from_utf8_lossy(parts.headers.get(DIRECTORY).map_or_default(http::HeaderValue::as_bytes)).into_owned() }),
        };
        Ok(Self { program: program.into(), arguments: arguments.to_vec(), directory, environment })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(crate) struct Binary {
    path: PathBuf,
    id: FileId,
    modified: Timestamp,
}

impl Binary {
    pub(crate) fn read(path: &Path) -> io::Result<Self> {
        let stated = fs_err::metadata(path)?;
        let modified = Timestamp::try_from(stated.modified()?).map_err(io::Error::other)?;
        let id = cfg_select! {
            unix => (stated.dev(), stated.ino()),
            windows => (stated.volume_serial_number(), stated.file_index()),
        };
        Ok(Self { path: fs_err::canonicalize(path)?, id, modified })
    }
}

#[derive(Debug, Clone, Default, Serialize)]
pub(crate) struct Spawned {
    pub(crate) binary: Option<Binary>,
    pub(crate) pid: Option<u32>,
    #[serde(skip)]
    search: Option<OsString>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum RequestError {
    #[error("request path names no program")]
    Program,
    #[error("request path is not UTF-8")]
    Encoding { source: Utf8Error },
    #[error("{DIRECTORY} holds {value}, no absolute directory")]
    Directory { value: String },
}

#[derive(Debug, thiserror::Error)]
enum LaunchError {
    #[error("cannot read directory {}", directory.display())]
    Directory { directory: PathBuf, source: io::Error },
    #[error("cannot find {} on PATH", program.display())]
    Missing { program: PathBuf, source: which::Error },
    #[error("cannot read program {}", program.display())]
    Program { program: PathBuf, source: io::Error },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn located(command: &Command, search: Option<OsString>) -> Result<(PathBuf, Binary), LaunchError> {
    let (program, directory) = (command.program.clone(), command.directory.clone());
    let read = task::spawn_blocking(move || {
        fs_err::metadata(&directory).map_err(|source| LaunchError::Directory { directory: directory.clone(), source })?;
        let resolved = which::which_in(&program, search, &directory).map_err(|source| LaunchError::Missing { program: program.clone(), source })?;
        let binary = Binary::read(&resolved).map_err(|source| LaunchError::Program { program, source })?;
        Ok((resolved, binary))
    });
    read.await.map_err(|source| LaunchError::Program { program: command.program.clone(), source: source.into() })?
}

pub(crate) async fn moved(command: &Command, servers: &watch::Sender<BTreeMap<Command, Spawned>>) -> bool {
    let Some(Spawned { binary: Some(held), pid: _, search }) = servers.borrow().get(command).cloned() else { return false };
    match located(command, search).await {
        Ok((_, binary)) => binary != held,
        Err(error) => {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), program = %command.program.display(), "server program unread");
            false
        }
    }
}

pub(crate) fn connect(command: Command, servers: watch::Sender<BTreeMap<Command, Spawned>>) -> impl FnMut(CancellationToken) -> Started + Send + 'static {
    move |stop: CancellationToken| {
        let (command, servers, (attached, attachment)) = (command.clone(), servers.clone(), oneshot::channel());
        let (resolving, recording) = (command.clone(), servers.clone());
        let mut exited = async move {
            let Command { program: _, arguments, directory, environment } = &resolving;
            let login = match rasm_process::login(directory, time::Instant::now().checked_add(LOGIN), GRACE, &stop).await {
                Ok(login) => login,
                Err(error) => return Report::new(&error).to_string(),
            };
            let environment = Vec::from_iter(iter::chain(login, environment.iter().map(|(name, value)| (OsString::from(name), OsString::from(value)))));
            let searched = |name: &OsString| {
                cfg_select! {
                    windows => name.eq_ignore_ascii_case("PATH"),
                    _ => name == "PATH",
                }
            };
            let search = environment.iter().rfind(|(name, _)| searched(name)).map(|(_, value)| value.clone());
            let located = located(&resolving, search.clone()).await;
            let binary = located.as_ref().ok().map(|(_, binary)| binary.clone());
            recording.send_modify(|recorded| drop(recorded.insert(resolving.clone(), Spawned { binary, pid: None, search })));
            let resolved = match located {
                Ok((resolved, _)) => resolved,
                Err(error) => return Report::new(&error).to_string(),
            };
            let mut process = tokio::process::Command::new(resolved);
            process.args(arguments).current_dir(directory).env_clear().envs(environment).stderr(Stdio::piped());
            let attach = async |streams| attached.send(streams).map_err(|rasm_process::Streams { id: _, stdin: _, stdout: _, stderr: _ }| io::Error::from(io::ErrorKind::BrokenPipe));
            match rasm_process::run(process, Some(BUFFER), None, GRACE, &stop, attach).await {
                Ok(status) | Err(rasm_process::ProcessError { program: _, process: Some((_, Some(status))), failures: _ }) => status.to_string(),
                Err(error) => Report::new(&error).to_string(),
            }
        }
        .boxed();
        async move {
            let streams = match future::select(attachment, &mut exited).await {
                Either::Left((Ok(streams), _)) => streams,
                Either::Left((Err(oneshot::error::RecvError { .. }), _)) => return Err(Exit { status: exited.await.into(), stderr: Vec::new() }),
                Either::Right((status, _)) => return Err(Exit { status: status.into(), stderr: Vec::new() }),
            };
            let (reader, writer) = streams.stdout.zip(streams.stdin).ok_or_else(|| Exit { status: io::Error::from(io::ErrorKind::BrokenPipe).to_string().into(), stderr: Vec::new() })?;
            servers.send_if_modified(|servers| servers.get_mut(&command).is_some_and(|server| server.pid.replace(streams.id.get()).is_none()));
            let read = |stderr| AbortOnDropHandle::new(task::spawn(rasm_process::tail(stderr, TAIL, LINE, |line| tracing::debug!(line, "server stderr")).in_current_span()));
            let ended = future::join(exited, OptionFuture::from(streams.stderr.map(read)))
                .inspect(move |_| _ = servers.send_if_modified(|servers| servers.get_mut(&command).and_then(|server| server.pid.take()).is_some()));
            let unread = |error: &task::JoinError| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "server stderr unread");
            let closed = ended
                .map(move |(status, tail)| Exit { status: status.into(), stderr: tail.transpose().inspect_err(unread).ok().flatten().into_iter().flatten().map(String::into_boxed_str).collect() });
            Ok(Link { reader, writer, closed: closed.boxed() })
        }
        .boxed()
    }
}
