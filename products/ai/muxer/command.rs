use core::future::ready;
use core::iter;
use core::str::Utf8Error;
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
use std::ffi::OsString;
use std::fs::Metadata;
use std::{io, panic};
#[cfg(unix)]
use std::os::unix::fs::MetadataExt as _;
#[cfg(windows)]
use std::os::windows::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use axum::extract::FromRequestParts;
use axum::response::{IntoResponse, Response};
use http::header::ToStrError;
use http::request::Parts;
use http::{HeaderName, StatusCode};
use jiff::Timestamp;
use percent_encoding::percent_decode_str;
use rasm_process::ProcessError;
use serde::Serialize;
use tokio::task;

use crate::Daemon;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const DIRECTORY: HeaderName = HeaderName::from_static("mcp-muxer-directory");
pub(crate) const GRACE: Duration = Duration::from_millis(500);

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
            let arguments = segments.try_collect::<Vec<_>>()?;
            let environment = parts.uri.query().map_or_default(|query| form_urlencoded::parse(query.as_bytes()).into_owned().collect());
            let directory = match parts.headers.get(DIRECTORY).map(|value| (value.to_str().map(Path::new), value)) {
                None => Ok(state.home.clone()),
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
            let path = which::which_in(&program, search, directory).map_err(|source| LaunchError::Missing { program, source })?;
            fs_err::metadata(&path).and_then(|metadata| Binary::new(path, &metadata)).map_err(LaunchError::Program)
        });
        located.await.unwrap_or_else(|failure| panic::resume_unwind(failure.into_panic()))
    }

    pub(crate) async fn prepare(&self, launch: &Mutex<Launch>) -> Result<tokio::process::Command, LaunchError> {
        const LOGIN: Duration = Duration::from_secs(10);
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
        let mut child = tokio::process::Command::new(binary?.path);
        child.args(&self.arguments).current_dir(&self.directory).env_clear().envs(environment).stderr(Stdio::piped());
        Ok(child)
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
    #[error(transparent)]
    Program(#[from] io::Error),
    #[error(transparent)]
    Process(#[from] ProcessError),
}
