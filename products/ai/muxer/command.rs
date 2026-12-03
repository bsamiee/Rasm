use core::error::Error;
use core::future::ready;
use core::iter;
use core::pin::Pin;
use core::str::Utf8Error;
use core::time::Duration;
use std::collections::{BTreeMap, VecDeque};
use std::error::Report;
use std::ffi::OsString;
use std::fs::Metadata;
#[cfg(unix)]
use std::os::unix::fs::MetadataExt as _;
#[cfg(windows)]
use std::os::windows::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;
use std::{io, panic};

use axum::extract::FromRequestParts;
use axum::response::{IntoResponse, Response};
use futures::future::OptionFuture;
use http::header::ToStrError;
use http::request::Parts;
use http::{HeaderName, StatusCode};
use jiff::Timestamp;
use percent_encoding::percent_decode_str;
use rasm_process::{Input, Output, ProcessError, Streams};
use serde::Serialize;
use tokio::sync::oneshot;
use tokio::task;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use crate::Routes;
use crate::proxy::{Exit, Link};

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const DIRECTORY: HeaderName = HeaderName::from_static("mcp-muxer-directory");

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(crate) struct Binary {
    pub(crate) path: PathBuf,
    id: cfg_select! {
        unix => { (u64, u64) }
        windows => { (Option<u32>, Option<u64>) }
    },
    modified: Timestamp,
}

impl Binary {
    fn new(path: PathBuf, metadata: &Metadata) -> io::Result<Self> {
        let modified = Timestamp::try_from(metadata.modified()?).map_err(io::Error::other)?;
        let id = cfg_select! {
            unix => (metadata.dev(), metadata.ino()),
            windows => (metadata.volume_serial_number(), metadata.file_index()),
        };
        Ok(Self { path, id, modified })
    }

    pub(crate) async fn read(path: PathBuf) -> io::Result<Self> {
        let metadata = fs_err::tokio::metadata(&path).await?;
        Self::new(path, &metadata)
    }
}

#[derive(Debug, Clone, Default, Serialize)]
pub(crate) struct Launch {
    pub(crate) binary: Option<Binary>,
    pub(crate) pid: Option<u32>,
    #[serde(skip)]
    pub(crate) search: Option<OsString>,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
pub(crate) struct Command {
    pub(crate) program: PathBuf,
    pub(crate) arguments: Vec<String>,
    pub(crate) directory: PathBuf,
    pub(crate) environment: BTreeMap<String, String>,
}

impl FromRequestParts<Routes> for Command {
    type Rejection = RequestError;

    fn from_request_parts(parts: &mut Parts, state: &Routes) -> impl Future<Output = Result<Self, RequestError>> + Send {
        ready(try bikeshed Result<Self, RequestError> {
            let mut segments = parts
                .uri
                .path()
                .split('/')
                .filter(|segment| !segment.is_empty())
                .map(|segment| percent_decode_str(segment).decode_utf8().map(String::from).map_err(|source| RequestError::Encoding { source }));
            let program = segments.next().ok_or(RequestError::Program)??;
            let arguments = segments.collect::<Result<Vec<_>, _>>()?;
            let environment = parts.uri.query().map_or_default(|query| form_urlencoded::parse(query.as_bytes()).into_owned().collect());
            let directory = match parts.headers.get(DIRECTORY).map(|value| (value.to_str().map(Path::new), value)) {
                None => Ok(state.daemon.policy.root.clone()),
                Some((Ok(path), _)) if path.is_absolute() => Ok(path.to_owned()),
                Some((Ok(_) | Err(ToStrError { .. }), value)) => Err(RequestError::Directory { value: String::from_utf8_lossy(value.as_bytes()).into_owned() }),
            }?;
            Self { program: program.into(), arguments, directory, environment }
        })
    }
}

impl Command {
    pub(crate) async fn locate(&self, search: Option<OsString>) -> Result<Binary, LaunchError> {
        let (program, directory) = (self.program.clone(), self.directory.clone());
        let located = task::spawn_blocking(move || {
            let path = which::which_in(&program, search, directory).map_err(|source| LaunchError::Missing { program: program.clone(), source })?;
            fs_err::metadata(&path).and_then(|metadata| Binary::new(path, &metadata)).map_err(|source| LaunchError::Program { program, source })
        });
        located.await.unwrap_or_else(|error| panic::resume_unwind(error.into_panic()))
    }

    pub(crate) async fn start(self, launch: Arc<Mutex<Launch>>, stop: CancellationToken) -> Result<Link<Output, Input, Pin<Box<impl Future<Output = Exit> + Send>>>, Exit> {
        const LOGIN: Duration = Duration::from_secs(10);
        const GRACE: Duration = Duration::from_millis(500);
        const BUFFER: usize = 256 << 10;
        const TAIL: usize = 8;
        const LINE: u64 = 4 << 10;
        let report = |error: &dyn Error| Exit { status: Report::new(error).to_string().into(), stderr: Vec::new() };
        let login = rasm_process::login(&self.directory, Instant::now().checked_add(LOGIN), GRACE, &stop).await.map_err(|error| report(&error))?;
        let environment = Vec::from_iter(iter::chain(login, self.environment.iter().map(|(name, value)| (OsString::from(name), OsString::from(value)))));
        let search = environment
            .iter()
            .rfind(|(name, _)| {
                cfg_select! {
                    windows => name.eq_ignore_ascii_case("PATH"),
                    _ => name == "PATH",
                }
            })
            .map(|(_, value)| value.clone());
        let binary = self.locate(search.clone()).await;
        launch.set(Launch { binary: binary.as_ref().ok().cloned(), pid: None, search });
        let binary = binary.map_err(|error| report(&error))?;
        let mut child = tokio::process::Command::new(binary.path);
        child.args(&self.arguments).current_dir(&self.directory).env_clear().envs(environment).stderr(Stdio::piped());
        let (sender, receiver) = oneshot::channel();
        let mut run = Box::pin(async move {
            let mut tail = VecDeque::new();
            let attach = async |Streams { id, stdin, stdout, stderr }: Streams| {
                launch.with_mut(|held| held.pid = Some(id.get()));
                let pair = stdout.zip(stdin).ok_or(io::ErrorKind::BrokenPipe)?;
                sender.send(pair).map_err(|(_, _)| io::ErrorKind::BrokenPipe)?;
                tail = OptionFuture::from(stderr.map(|stderr| rasm_process::tail(stderr, TAIL, LINE, |line| tracing::debug!(line, "server stderr")))).await.unwrap_or_default();
                Ok(())
            };
            let status = match rasm_process::run(child, Some(BUFFER), None, GRACE, &stop, attach).await {
                Ok(status) | Err(ProcessError { program: _, process: Some((_, Some(status))), failures: _ }) => status.to_string(),
                Err(error) => Report::new(&error).to_string(),
            };
            launch.with_mut(|held| held.pid = None);
            Exit { status: status.into(), stderr: Vec::from_iter(tail.into_iter().map(String::into_boxed_str)) }
        });
        tokio::select! {
            Ok((reader, writer)) = receiver => Ok(Link { reader, writer, closed: run }),
            exit = &mut run => Err(exit),
        }
    }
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

impl IntoResponse for RequestError {
    fn into_response(self) -> Response { (StatusCode::BAD_REQUEST, Report::new(&self).to_string()).into_response() }
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum LaunchError {
    #[error("cannot find {} on PATH", program.display())]
    Missing { program: PathBuf, source: which::Error },
    #[error("cannot read program {}", program.display())]
    Program { program: PathBuf, source: io::Error },
}
