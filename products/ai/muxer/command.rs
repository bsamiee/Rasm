use core::future::ready;
use core::iter;
use core::num::NonZero;
use core::str::{self, Utf8Error};
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;
use std::{io, panic};

use axum::extract::FromRequestParts;
use axum::response::{IntoResponse, Response};
use file_id::FileId;
use http::request::Parts;
use http::{HeaderName, StatusCode};
use jiff::Timestamp;
use percent_encoding::percent_decode_str;
use rasm_process::{Group, ProcessError};
use serde::Serialize;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::task;

use crate::Daemon;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const DIRECTORY: HeaderName = HeaderName::from_static("mcp-muxer-directory");
pub(crate) const GRACE: Duration = Duration::from_millis(500);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(crate) struct Binary {
    pub(crate) path: PathBuf,
    id: FileId,
    modified: Timestamp,
}

impl Binary {
    pub(crate) async fn read(path: PathBuf) -> io::Result<Self> {
        let modified = Timestamp::try_from(fs_err::tokio::metadata(&path).await?.modified()?).map_err(io::Error::other)?;
        let id = file_id::get_file_id(&path)?;
        Ok(Self { path, id, modified })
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
    arguments: Vec<String>,
    pub(crate) directory: PathBuf,
    environment: BTreeMap<String, String>,
}

impl FromRequestParts<Arc<Daemon>> for Command {
    type Rejection = RequestError;

    fn from_request_parts(parts: &mut Parts, state: &Arc<Daemon>) -> impl Future<Output = Result<Self, RequestError>> + Send {
        ready(try bikeshed Result<Self, RequestError> {
            let mut segments = parts
                .uri
                .path()
                .split('/')
                .filter(|segment| !segment.is_empty())
                .map(|segment| percent_decode_str(segment).decode_utf8().map(String::from).map_err(|source| RequestError::Encoding { source }));
            let program = segments.next().ok_or(RequestError::Program)??;
            let directory = match parts.headers.get(DIRECTORY) {
                None => state.home.as_path(),
                Some(value) => str::from_utf8(value.as_bytes())
                    .map_err(|source| RequestError::Encoding { source })
                    .and_then(|text| Some(Path::new(text)).filter(|path| path.is_absolute()).ok_or_else(|| RequestError::Directory { value: text.to_owned() }))?,
            };
            Self {
                program: program.into(),
                arguments: segments.collect::<Result<_, _>>()?,
                directory: directory.to_owned(),
                environment: parts.uri.query().map_or_default(|query| form_urlencoded::parse(query.as_bytes()).into_owned().collect()),
            }
        })
    }
}

impl Command {
    pub(crate) async fn locate(&self, search: Option<OsString>) -> Result<Binary, LaunchError> {
        let (program, directory) = (self.program.clone(), self.directory.clone());
        let located = task::spawn_blocking(move || which::which_in(&program, search, directory).map_err(|source| LaunchError::Missing { program, source }));
        let path = located.await.unwrap_or_else(|failure| panic::resume_unwind(failure.into_panic()))?;
        Binary::read(path).await.map_err(LaunchError::Program)
    }

    pub(crate) async fn spawn(&self, launch: &Mutex<Launch>) -> Result<(Group, impl AsyncRead + Send + Unpin + 'static, impl AsyncWrite + Send + Unpin + 'static), LaunchError> {
        const LOGIN: Duration = Duration::from_secs(10);
        const BUFFER: NonZero<usize> = NonZero::new(256 << 10).unwrap();
        let login = rasm_process::login(&self.directory, LOGIN, GRACE).await?;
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
        let mut command = tokio::process::Command::new(binary?.path);
        command.args(&self.arguments).current_dir(&self.directory).env_clear().envs(environment).stderr(Stdio::piped());
        let spawned = rasm_process::spawn(command, BUFFER, GRACE)?;
        launch.with_mut(|held| held.pid = spawned.0.id());
        Ok(spawned)
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum RequestError {
    #[error("request path names no program")]
    Program,
    #[error("request path or {DIRECTORY} header is not UTF-8")]
    Encoding { source: Utf8Error },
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
    Process(#[from] ProcessError),
}
