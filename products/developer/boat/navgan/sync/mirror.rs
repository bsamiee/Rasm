use core::iter;
use core::time::Duration;
use std::error::Report;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use itertools::Itertools as _;
use rasm_worktrees::{History, References, Snapshot, Worktree, remote_url};
use tempfile::NamedTempFile;
use url::Url;
use uuid::Uuid;

use super::credentials::RunCredentials;
use super::exchange::{self, CancelProbe, Event, Exchange, NeverCancel, Sink, Spec, Stdin};
use super::{DEFAULT_BRANCHES, DEFAULT_REMOTE, Held, arguments, detached, invoke};
use crate::SERVICE;
use crate::errors::AppError;
use crate::runner::{Finished, Host, Trailer, content_hash};
use crate::transport::{TransferError, text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct MirrorRequest<'run> {
    pub(crate) project: &'run str,
    pub(crate) info: &'run Worktree,
    pub(crate) snapshot: &'run Snapshot,
    pub(crate) history: History,
    pub(crate) held: &'run Held,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum PackRoute {
    #[default]
    None,
    Ssh,
    SignedUrl,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize)]
pub(crate) struct Outcome<T> {
    #[serde(skip)]
    pub(crate) end: T,
    #[serde(skip)]
    pub(crate) nonce: Uuid,
    pub(crate) pack_bytes: u64,
    pub(crate) full_retry: bool,
    #[serde(rename = "runner_installed")]
    pub(crate) installed: bool,
    #[serde(skip)]
    pub(crate) cancelled: bool,
    #[serde(skip)]
    pub(crate) sync: Held,
    pub(crate) pack_route: PackRoute,
    pub(crate) upload_fallback: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RunEnd {
    Done(Finished),
    Lost { status: Option<i32> },
}

#[derive(Clone, Copy, derive_more::Debug)]
pub(crate) struct Reconnect<'run> {
    #[debug(skip)]
    pub(crate) repair: &'run dyn Fn() -> Result<bool, AppError>,
    pub(crate) window: Duration,
}

#[derive(Debug, Clone, Default, serde::Serialize)]
pub(crate) struct Caller {
    pub(crate) directory: Option<String>,
    pub(crate) input: bool,
    #[serde(skip)]
    pub(crate) root: Option<String>,
    #[serde(skip)]
    pub(crate) beside: bool,
    pub(crate) paths: Vec<PathBuf>,
}

#[derive(Debug, Clone)]
pub(crate) enum RunMode<'run> {
    Run { caller: Caller, reconnect: Option<Reconnect<'run>> },
    Serve { ready_port: Option<u16>, desktop: bool },
}

impl Default for RunMode<'_> {
    fn default() -> Self { Self::Run { caller: Caller::default(), reconnect: None } }
}

#[derive(Debug, Clone)]
pub(crate) struct RunInput<'run> {
    pub(crate) command: &'run str,
    pub(crate) credentials: &'run RunCredentials,
    pub(crate) workspace: Option<&'run str>,
    pub(crate) mode: RunMode<'run>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct FetchedPatch {
    pub(crate) patch: Vec<u8>,
    pub(crate) route: PackRoute,
    pub(crate) fallback: Option<String>,
}

enum Pack {
    Empty,
    OverSsh { file: NamedTempFile, bytes: u64 },
    Uploaded(String),
}

struct Session<'run> {
    host: &'run Host,
    request: &'run MirrorRequest<'run>,
    run: Option<&'run RunInput<'run>>,
    cancel: &'run dyn CancelProbe,
    listed: Vec<u8>,
    digest: String,
    refs: &'run References,
    kept: Vec<&'run str>,
    remote: Option<String>,
}

impl Session<'_> {
    fn send(&self, sink: &mut dyn Sink, sent: Outcome<()>, prepared: Option<Pack>) -> Result<(Exchange, Outcome<()>), AppError> {
        let MirrorRequest { history, held, .. } = *self.request;
        let listed = (sent.full_retry || held.refs_digest.as_ref() != Some(&self.digest)).then_some(self.listed.as_slice());
        let (pack, sent) = match prepared {
            Some(pack) => (pack, sent),
            None => self.pack(listed.is_some(), Outcome { nonce: Uuid::new_v4(), ..sent })?,
        };
        let exchange = self.exchange(&sent, &pack, listed, sink)?;
        let sent = Outcome { cancelled: exchange.cancelled, ..sent };
        match exchange.trailer {
            Some(Trailer::Done(_)) if !exchange.beside => {
                let synced = Held { mode: history, known: self.kept.iter().copied().map(str::to_owned).collect(), refs_digest: Some(self.digest.clone()) };
                Ok((exchange, Outcome { sync: synced, ..sent }))
            }
            None if !exchange.cancelled && exchange.runner_missing() && !sent.installed => {
                self.host.install()?;
                self.send(sink, Outcome { installed: true, ..sent }, Some(pack))
            }
            Some(Trailer::NeedFull) if exchange.cancelled => Ok((exchange, sent)),
            Some(Trailer::NeedFull) if sent.full_retry => Err(TransferError::PackRefused.into()),
            Some(Trailer::NeedFull) => self.send(sink, Outcome { full_retry: true, ..sent }, None),
            Some(Trailer::Done(_)) | None => Ok((exchange, sent)),
        }
    }

    fn pack(&self, send_refs: bool, sent: Outcome<()>) -> Result<(Pack, Outcome<()>), AppError> {
        let MirrorRequest { info, history, held, .. } = *self.request;
        let known = (!sent.full_retry).then_some((held.mode, held.known.as_slice()));
        let tags = send_refs.then(|| self.refs.tags()).into_iter().flatten().map(|tag| tag.object);
        match history.thin_pack(info, self.kept.iter().copied().chain(tags), known)? {
            None => Ok((Pack::Empty, sent)),
            Some(file) => {
                let bytes = file.as_file().metadata().map_err(TransferError::io("reading the pack"))?.len();
                let name = format!("{}.pack", sent.nonce.simple());
                let upload = self.host.upload_threshold().filter(|&threshold| bytes > threshold).map(|_| self.host.upload(&name, file.path()));
                let (pack, pack_route, upload_fallback) = match upload {
                    Some(Ok(())) => (Pack::Uploaded(name), PackRoute::SignedUrl, sent.upload_fallback),
                    refused => (Pack::OverSsh { file, bytes }, PackRoute::Ssh, refused.and_then(Result::err).map(|error| error.to_string()).or(sent.upload_fallback)),
                };
                Ok((pack, Outcome { pack_bytes: sent.pack_bytes + bytes, pack_route, upload_fallback, ..sent }))
            }
        }
    }

    fn exchange(&self, sent: &Outcome<()>, pack: &Pack, refs: Option<&[u8]>, sink: &mut dyn Sink) -> Result<Exchange, AppError> {
        let MirrorRequest { project, info, snapshot, history, .. } = *self.request;
        let Self { host, run, cancel, .. } = *self;
        let flag = |stated: bool| stated.then(|| "1".to_owned());
        let (mode, stdin, orphan_grace, reconnect, stated) = match run.map(|run| &run.mode) {
            None => ("sync", Stdin::Closed, exchange::CANCEL_GRACE, None, Vec::new()),
            Some(RunMode::Serve { ready_port, desktop }) => ("serve", Stdin::Held, Duration::ZERO, None, vec![("ready", ready_port.map(|port| port.to_string())), ("desktop", flag(*desktop))]),
            Some(RunMode::Run { caller: Caller { directory, input, root, beside, .. }, reconnect }) => {
                let reconnect = reconnect.filter(|_| !input);
                let window = reconnect.map(|reconnect| reconnect.window.as_secs().to_string());
                let stated = vec![("window", window), ("directory", directory.clone()), ("input", flag(*input)), ("root", root.clone()), ("beside", flag(*beside))];
                let stdin = match input {
                    true => Stdin::Forwarded,
                    false => Stdin::Held,
                };
                (reconnect.map_or("attached-run", |_| "run"), stdin, exchange::CANCEL_GRACE, reconnect, stated)
            }
        };
        let (pack, file) = match pack {
            Pack::Empty => ("0".to_owned(), None),
            Pack::OverSsh { file, bytes } => (bytes.to_string(), Some(file.reopen().map_err(TransferError::io("opening the pack"))?)),
            Pack::Uploaded(name) => (format!("@{name}"), None),
        };
        let nonce = sent.nonce.simple().to_string();
        let named = [
            ("nonce", Some(nonce.clone())),
            ("wip", Some(snapshot.commit.clone())),
            ("head", Some(info.head.clone())),
            ("branch", info.branch.clone()),
            ("refs", Some(refs.map_or("keep", |_| "send").to_owned())),
            ("history", Some(history.to_string())),
            ("pack", Some(pack)),
            ("spec", host.spec_hash()),
            ("command", run.map(|run| run.command.to_owned())),
            ("workspace", run.and_then(|run| run.workspace).map(str::to_owned)),
        ];
        let added = snapshot.added().filter(|path| !path.contains(&b'\n')).flat_map(|path| line(b"new", path));
        let ignored = snapshot.excludes().flat_map(|rule| line(b"ignore", rule));
        let remote = self.remote.iter().flat_map(|url| line(b"remote", url.as_bytes()));
        let credentials = run.into_iter().flat_map(|run| run.credentials.header());
        let spec = Spec {
            args: arguments(mode, project, iter::chain(named, stated)),
            nonce: &nonce,
            header: credentials.chain(refs.into_iter().flatten().copied()).chain(added).chain(ignored).chain(remote).chain(*b"\n").collect(),
            pack: file,
            sync_limit: Some(Duration::from_secs(600 + sent.pack_bytes.div_ceil(1_000_000))),
            stdin,
            orphan_grace,
        };
        match reconnect {
            Some(reconnect) => detached::run(host, spec, project, sink, cancel, reconnect),
            None => exchange::run(host, spec, None, sink, cancel),
        }
    }
}

pub(crate) struct LogSink<'run>(pub(crate) &'run mut dyn Write, pub(crate) Vec<Event>);

impl Sink for LogSink<'_> {
    fn stdout(&mut self, bytes: &[u8]) { io::stderr().lock().write_all(bytes).unwrap_or_else(crate::output::note); }

    fn stderr(&mut self, bytes: &[u8]) { self.0.write_all(bytes).and_then(|()| self.0.flush()).unwrap_or_else(crate::output::note); }

    fn event(&mut self, event: Event) { self.1.push(event); }

    fn note(&mut self, message: core::fmt::Arguments<'_>) { self.stderr(format!("{SERVICE}: {message}\n").as_bytes()); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn mirror(host: &Host, request: &MirrorRequest<'_>, log: &mut dyn Write) -> Result<Outcome<String>, AppError> {
    let (exchange, sent) = session(host, request, None, &mut LogSink(log, Vec::new()), &NeverCancel)?;
    match exchange.trailer {
        Some(Trailer::Done(Finished { tree, .. })) => Ok(Outcome { end: tree, ..sent }),
        Some(Trailer::NeedFull) | None => Err(failed(&exchange).into()),
    }
}

pub(crate) fn run_command(host: &Host, request: &MirrorRequest<'_>, run: &RunInput<'_>, sink: &mut dyn Sink, cancel: &dyn CancelProbe) -> Result<Outcome<RunEnd>, AppError> {
    let (exchange, sent) = session(host, request, Some(run), sink, cancel)?;
    match exchange.trailer {
        Some(Trailer::Done(finished)) => Ok(Outcome { end: RunEnd::Done(finished), ..sent }),
        None if exchange.runner_missing() => Err(failed(&exchange).into()),
        Some(Trailer::NeedFull) | None => Ok(Outcome { end: RunEnd::Lost { status: exchange.status }, ..sent }),
    }
}

fn failed(exchange: &Exchange) -> TransferError {
    match exchange.status {
        Some(255) => TransferError::Connection,
        _ if exchange.runner_missing() => TransferError::RunnerMissing,
        status => TransferError::NoResult { status },
    }
}

pub(crate) fn fetch_patch(host: &Host, project: &str, nonce: Uuid, patch_bytes: u64, directory: &Path) -> Result<FetchedPatch, AppError> {
    let nonce = nonce.simple();
    let read = |discard: Option<&str>| {
        let args = arguments("fetch-patch", project, [("nonce", Some(nonce.to_string())), ("discard", discard.map(str::to_owned))]);
        let (ran, _) = invoke(host, &args, &[], Duration::MAX)?;
        ran.status.success().ok_or_else(|| TransferError::Ssh { step: "fetching the command's changes".to_owned(), status: ran.status, stderr: text(&ran.stderr) })?;
        Ok::<_, AppError>(ran.stdout)
    };
    let download = || {
        let file = NamedTempFile::with_prefix_in(format!("{SERVICE}-patch-"), directory).map_err(TransferError::io("creating the patch file"))?;
        host.download(&format!("{nonce}.patch"), file.path())?;
        Ok::<_, AppError>(fs_err::read(&file).map_err(TransferError::io("reading the downloaded patch"))?)
    };
    let fallback = |fallback| Ok(FetchedPatch { patch: read(None)?, route: PackRoute::Ssh, fallback });
    match host.upload_threshold().filter(|&threshold| patch_bytes > threshold).map(|_| download()) {
        Some(Ok(patch)) if patch.len() as u64 == patch_bytes => {
            read(Some("1")).map_or_else(|error| crate::output::note(format_args!("could not remove the downloaded patch from the sandbox: {error}")), drop);
            Ok(FetchedPatch { patch, route: PackRoute::SignedUrl, fallback: None })
        }
        Some(Ok(patch)) => fallback(Some(format!("the download held {} bytes, not {patch_bytes}", patch.len()))),
        refused => fallback(refused.and_then(Result::err).map(|error| error.to_string())),
    }
}

fn session(host: &Host, request: &MirrorRequest<'_>, run: Option<&RunInput<'_>>, sink: &mut dyn Sink, cancel: &dyn CancelProbe) -> Result<(Exchange, Outcome<()>), AppError> {
    let MirrorRequest { info, snapshot, history, held, .. } = *request;
    let refs = match history {
        History::Head => References::default(),
        History::Full => References::remote(&info.root, DEFAULT_REMOTE, true)?,
    };
    let default = refs.default_branch(DEFAULT_REMOTE, DEFAULT_BRANCHES);
    let listed: Vec<_> = refs.tags().chain(default).flat_map(|reference| line(reference.object.as_bytes(), reference.name)).collect();
    let digest = content_hash(&[format!("{history} {}\n", info.branch.iter().format("")).as_bytes(), &listed].concat());
    let kept = iter::chain([snapshot.commit.as_str(), info.head.as_str()], default.map(|branch| branch.object)).unique().collect();
    let remote = remote_url(&info.root, DEFAULT_REMOTE)?.and_then(|url| origin_url(&url));
    Session { host, request, run, cancel, listed, digest, refs: &refs, kept, remote }.send(sink, Outcome { sync: held.clone(), ..Outcome::default() }, None)
}

fn line<'field>(key: &'field [u8], value: &'field [u8]) -> impl Iterator<Item = u8> { iter::chain(key, b" ").chain(value).chain(b"\n").copied() }

fn origin_url(raw: &str) -> Option<String> {
    let raw = raw.trim();
    let parsed = match raw.split_once(':')? {
        (_, path) if path.starts_with("//") => Url::parse(raw),
        (authority, path) => Url::parse(&format!("ssh://{authority}/{path}")),
    };
    match parsed {
        Ok(url) if matches!(url.scheme(), "https" | "http" | "ssh" | "git" | "git+ssh") => {
            let [owner, name] = url.path_segments()?.filter(|part| !part.is_empty()).collect_array()?;
            let name = name.strip_suffix(".git").unwrap_or(name);
            let valid = |part: &str| !part.is_empty() && !part.starts_with('.') && part.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte));
            let hosted = url.host_str().is_some_and(|host| ["github.com", "www.github.com"].iter().any(|github| host.eq_ignore_ascii_case(github)));
            (hosted && valid(owner) && valid(name)).then(|| format!("https://github.com/{owner}/{name}.git"))
        }
        Ok(_) => None,
        Err(source) => {
            tracing::debug!(error = %Report::new(source), "cannot parse the origin URL");
            None
        }
    }
}
