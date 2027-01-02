use core::iter;
use core::time::Duration;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use gix_ref::{Category, Reference, Target};
use rasm_worktrees::{Pack, Snapshot};
use serde_with::{DisplayFromStr, serde_as};
use tempfile::NamedTempFile;
use uuid::Uuid;

use super::credentials::RunCredentials;
use super::exchange::{self, CancelProbe, Event, Exchange, NeverCancel, Sink, Spec, Stdin};
use super::{DEFAULT_BRANCHES, MirrorState, arguments, detached, invoke};
use crate::SERVICE;
use crate::cli::ServeArgs;
use crate::errors::AppError;
use crate::project::{Definition, forwarded_remote};
use crate::runner::{Finished, Host, REMOTE_STATE_DIR, Trailer, content_hash};
use crate::transport::{self, TransferError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct MirrorRequest<'run> {
    pub(crate) project: &'run Definition,
    pub(crate) snapshot: &'run Snapshot<'run>,
    pub(crate) held: &'run MirrorState,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum PackRoute {
    #[default]
    None,
    Ssh,
    SignedUrl,
}

#[serde_as]
#[derive(Debug, Default, serde::Serialize)]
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
    pub(crate) sync: MirrorState,
    pub(crate) pack_route: PackRoute,
    #[serde_as(as = "Option<DisplayFromStr>")]
    pub(crate) upload_fallback: Option<AppError>,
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

#[derive(Debug, Default, serde::Serialize)]
pub(crate) struct Caller {
    pub(crate) directory: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) scratch: Option<PathBuf>,
    pub(crate) input: bool,
    #[serde(skip)]
    pub(crate) root: Option<String>,
    #[serde(skip)]
    pub(crate) beside: bool,
    pub(crate) paths: Vec<PathBuf>,
}

#[derive(Debug)]
pub(crate) enum RunMode<'run> {
    Run { reconnect: Option<Reconnect<'run>> },
    Serve(&'run ServeArgs),
}

#[derive(Debug)]
pub(crate) struct RunInput<'run> {
    pub(crate) nonce: Uuid,
    pub(crate) caller: &'run Caller,
    pub(crate) command: &'run str,
    pub(crate) credentials: &'run RunCredentials,
    pub(crate) workspace: Option<&'run str>,
    pub(crate) mode: RunMode<'run>,
}

pub(crate) struct LogSink<'run> {
    pub(crate) log: &'run mut dyn Write,
    pub(crate) failed_step: Option<String>,
}

impl Sink for LogSink<'_> {
    fn stdout(&mut self, bytes: &[u8]) { io::stderr().lock().write_all(bytes).unwrap_or_else(crate::output::note); }

    fn stderr(&mut self, bytes: &[u8]) { self.log.write_all(bytes).and_then(|()| self.log.flush()).unwrap_or_else(crate::output::note); }

    fn event(&mut self, event: Event) { self.failed_step = event.try_as_failed_step().or(self.failed_step.take()); }

    fn note(&mut self, message: core::fmt::Arguments<'_>) { self.stderr(format!("{SERVICE}: {message}\n").as_bytes()); }
}

enum Transfer {
    Empty,
    OverSsh { file: NamedTempFile, bytes: u64 },
    Uploaded(String),
}

struct Session<'run> {
    host: &'run Host<'run>,
    request: &'run MirrorRequest<'run>,
    run: Option<&'run RunInput<'run>>,
    cancel: &'run dyn CancelProbe,
    listed: Vec<u8>,
    digest: String,
    pack: Pack<'run>,
    checkout: Vec<u8>,
}

impl Session<'_> {
    fn send(&self, sink: &mut dyn Sink, sent: Outcome<()>, prepared: Option<Transfer>) -> Result<(Exchange, Outcome<()>), AppError> {
        let MirrorRequest { project, held, .. } = *self.request;
        let previous = (!sent.full_retry && held.shallow == self.pack.shallow).then_some(held);
        let listed = (previous.and_then(|state| state.refs_digest.as_ref()) != Some(&self.digest)).then_some(self.listed.as_slice());
        let (pack, sent) = match prepared {
            Some(pack) => (pack, sent),
            None => self.pack(previous, listed.is_some(), sent)?,
        };
        let exchange = self.exchange(&sent, &pack, listed, sink)?;
        let sent = Outcome { cancelled: exchange.cancelled, ..sent };
        match exchange.trailer {
            Some(Trailer::Done(_)) if !exchange.beside => {
                let synced = MirrorState { mode: project.config.sync.history, known: self.pack.tips.clone(), shallow: self.pack.shallow.clone(), refs_digest: Some(self.digest.clone()) };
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

    fn pack(&self, previous: Option<&MirrorState>, send_refs: bool, sent: Outcome<()>) -> Result<(Transfer, Outcome<()>), AppError> {
        let known = previous.map(|held| (held.mode, held.known.as_slice()));
        match self.pack.write(known, send_refs)? {
            None => Ok((Transfer::Empty, sent)),
            Some(file) => {
                let bytes = file.as_file().metadata().map_err(TransferError::io("reading the pack"))?.len();
                let name = format!("{}.pack", sent.nonce.simple());
                let upload = self.host.upload(&name, &file, bytes);
                let (pack, pack_route, upload_fallback) = match upload {
                    Some(Ok(())) => (Transfer::Uploaded(name), PackRoute::SignedUrl, sent.upload_fallback),
                    refused => (Transfer::OverSsh { file, bytes }, PackRoute::Ssh, refused.and_then(Result::err).or(sent.upload_fallback)),
                };
                Ok((pack, Outcome { pack_bytes: sent.pack_bytes + bytes, pack_route, upload_fallback, ..sent }))
            }
        }
    }

    fn exchange(&self, sent: &Outcome<()>, pack: &Transfer, refs: Option<&[u8]>, sink: &mut dyn Sink) -> Result<Exchange, AppError> {
        let MirrorRequest { project, snapshot, .. } = *self.request;
        let Self { host, run, cancel, .. } = *self;
        let flag = |stated: bool| stated.then(|| "1".to_owned());
        let (mode, stdin, orphan_grace, reconnect, tunnel, stated) = match run {
            None => ("sync", Stdin::Closed, exchange::CANCEL_GRACE, None, None, Vec::new()),
            Some(RunInput { mode: RunMode::Serve(serve), .. }) => {
                let stated = vec![("ready", serve.ready_port.map(|port| port.to_string())), ("desktop", flag(serve.desktop))];
                ("serve", Stdin::Held, Duration::ZERO, None, Some(host.target.tunnel(serve.bindings())), stated)
            }
            Some(RunInput { caller: Caller { input, root, beside, .. }, mode: RunMode::Run { reconnect }, .. }) => {
                let reconnect = reconnect.filter(|_| !input);
                let window = reconnect.map(|reconnect| reconnect.window.as_secs().to_string());
                let stated = vec![("window", window), ("input", flag(*input)), ("root", root.clone()), ("beside", flag(*beside))];
                let stdin = match input {
                    true => Stdin::Forwarded,
                    false => Stdin::Held,
                };
                (reconnect.map_or("attached-run", |_| "run"), stdin, exchange::CANCEL_GRACE, reconnect, None, stated)
            }
        };
        let (pack, file) = match pack {
            Transfer::Empty => ("0".to_owned(), None),
            Transfer::OverSsh { file, bytes } => (bytes.to_string(), Some(file.reopen().map_err(TransferError::io("opening the pack"))?)),
            Transfer::Uploaded(name) => (format!("@{name}"), None),
        };
        let nonce = sent.nonce.simple().to_string();
        let named = [
            ("nonce", Some(nonce.clone())),
            ("wip", Some(snapshot.commit.to_string())),
            ("head", Some(snapshot.head.to_string())),
            ("object_format", Some(snapshot.head.kind().to_string())),
            ("refs", Some(refs.map_or("keep", |_| "send").to_owned())),
            ("history", Some(project.config.sync.history.to_string())),
            ("pack", Some(pack)),
            ("spec", host.spec.map(|spec| spec.hash.clone())),
            ("command", run.map(|run| run.command.to_owned())),
            ("directory", run.and_then(|run| run.caller.directory.clone())),
            ("scratch", run.and_then(|run| run.caller.scratch.as_ref()).map(|_| "1".to_owned())),
            ("activation", run.filter(|run| run.caller.scratch.is_some()).and(project.config.run.script.as_deref()).map(|script| script.trim().to_owned())),
            ("workspace", run.and_then(|run| run.workspace).map(str::to_owned)),
        ];
        let shallow = self.pack.shallow.iter().flat_map(|id| line(*b"shallow", id.to_string().into_bytes()));
        let added = snapshot.staged_additions().filter(|path| !path.contains(&b'\n')).flat_map(|path| line(*b"new", path.iter().copied()));
        let ignored = snapshot.excludes().flat_map(|rule| line(*b"ignore", rule.iter().copied()));
        let credentials = run.into_iter().flat_map(|run| run.credentials.header());
        let spec = Spec {
            command: host.command(&arguments(mode, iter::chain(named, stated)), tunnel),
            nonce: &nonce,
            header: credentials.chain(refs.into_iter().flatten().copied()).chain(shallow).chain(added).chain(ignored).chain(self.checkout.iter().copied()).chain(*b"\n").collect(),
            pack: file,
            sync_limit: Some(Duration::from_mins(10) + Duration::from_secs(sent.pack_bytes.div_ceil(bytesize::MB))),
            stdin,
            orphan_grace,
        };
        match reconnect {
            Some(reconnect) => detached::run(host, spec, sink, cancel, reconnect),
            None => exchange::run(host, spec, None, sink, cancel),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn mirror(host: &Host<'_>, request: &MirrorRequest<'_>, log: &mut dyn Write) -> Result<Outcome<String>, AppError> {
    let (exchange, sent) = session(host, request, None, &mut LogSink { log, failed_step: None }, &NeverCancel)?;
    match exchange.trailer {
        Some(Trailer::Done(Finished { tree, .. })) => Ok(Outcome { end: tree, ..sent }),
        Some(Trailer::NeedFull) | None => Err(failed(&exchange).into()),
    }
}

pub(crate) fn run_command(host: &Host<'_>, request: &MirrorRequest<'_>, run: &RunInput<'_>, sink: &mut dyn Sink, cancel: &dyn CancelProbe) -> Result<Outcome<RunEnd>, AppError> {
    let (exchange, sent) = session(host, request, Some(run), sink, cancel)?;
    match exchange.trailer {
        Some(Trailer::Done(finished)) => Ok(Outcome { end: RunEnd::Done(finished), ..sent }),
        None if exchange.runner_missing() => Err(failed(&exchange).into()),
        Some(Trailer::NeedFull) | None => Ok(Outcome { end: RunEnd::Lost { status: exchange.status }, ..sent }),
    }
}

pub(crate) fn fetch_patch(host: &Host<'_>, nonce: Uuid, patch_bytes: u64, file: &NamedTempFile) -> Result<(PackRoute, Option<AppError>), AppError> {
    let nonce = nonce.simple();
    let fetch = |target: Option<&Path>| {
        let args = arguments("fetch-patch", [("nonce", Some(nonce.to_string())), ("discard", target.is_none().then(|| "1".to_owned()))]);
        let ran = invoke(host, &args, target, Duration::MAX)?;
        transport::completed(&ran, "fetching the command's changes").map_err(AppError::from)
    };
    match host.download(&format!("{REMOTE_STATE_DIR}/out/{nonce}.patch"), &mut file.as_file(), patch_bytes) {
        Some(Ok(())) => {
            fetch(None).unwrap_or_else(|error| crate::output::note(format_args!("could not remove the downloaded patch from the sandbox: {error}")));
            Ok((PackRoute::SignedUrl, None))
        }
        refused => {
            fetch(Some(file.path()))?;
            let received = file.as_file().metadata().map_err(TransferError::io("reading the patch size"))?.len();
            (received == patch_bytes).then_some((PackRoute::Ssh, refused.and_then(Result::err))).ok_or_else(|| TransferError::Incomplete { received, expected: patch_bytes }.into())
        }
    }
}

fn failed(exchange: &Exchange) -> TransferError {
    match exchange.status {
        Some(255) => TransferError::Connection,
        _ if exchange.runner_missing() => TransferError::RunnerMissing,
        status => TransferError::NoResult { status },
    }
}

fn session(host: &Host<'_>, request: &MirrorRequest<'_>, run: Option<&RunInput<'_>>, sink: &mut dyn Sink, cancel: &dyn CancelProbe) -> Result<(Exchange, Outcome<()>), AppError> {
    let MirrorRequest { snapshot, project, held } = *request;
    let history = project.config.sync.history;
    let remote = project.remote.as_ref();
    let pack = Pack::new(snapshot, history, remote, DEFAULT_BRANCHES, &[Category::Tag])?;
    let listed: Vec<_> = pack.references.iter().flat_map(reference_line).collect();
    let endpoint = remote.and_then(forwarded_remote).into_iter().flat_map(|(name, url)| line(*b"remote", name.iter().copied().chain(*b" ").chain(url)));
    let branch = snapshot.branch.iter().flat_map(|name| line(*b"branch", name.iter().copied()));
    let checkout: Vec<_> = branch.chain(endpoint).collect();
    let digest = content_hash(&[history.to_string().as_bytes(), &checkout, &listed].concat());
    let nonce = run.map_or_else(Uuid::new_v4, |input| input.nonce);
    Session { host, request, run, cancel, listed, digest, pack, checkout }.send(sink, Outcome { nonce, sync: held.clone(), ..Outcome::default() }, None)
}

fn line(key: impl IntoIterator<Item = u8>, value: impl IntoIterator<Item = u8>) -> impl Iterator<Item = u8> { iter::chain(key, *b" ").chain(value).chain(*b"\n") }

fn reference_line(reference: &Reference) -> impl Iterator<Item = u8> {
    let name = reference.name.as_bstr().iter().copied();
    match &reference.target {
        Target::Object(id) => itertools::Either::Left(line(id.to_string().into_bytes(), name)),
        Target::Symbolic(target) => itertools::Either::Right(line(*b"symref", name.chain(*b" ").chain(target.as_bstr().iter().copied()))),
    }
}
