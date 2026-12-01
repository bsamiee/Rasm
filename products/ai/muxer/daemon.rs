use core::iter;
use core::pin::pin;
use core::sync::atomic::{AtomicU64, Ordering};
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
use std::ffi::OsString;
use std::io::{self, Write as _};
#[cfg(unix)]
use std::os::unix::fs::MetadataExt as _;
#[cfg(windows)]
use std::os::windows::fs::MetadataExt as _;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;

use backon::ExponentialBuilder;
use camino::{Utf8Path, Utf8PathBuf};
use futures::future::{self, BoxFuture, Either, OptionFuture};
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use interprocess::local_socket::tokio::Stream;
use interprocess::local_socket::traits::tokio::Listener as _;
use jiff::Timestamp;
use opentelemetry::global;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_ipc::{Endpoint, Instance, IpcError, Opened, Refusal};
use rasm_mcp::{Exit, History, IdleTimeout, Link, Liveness, Policy, Pool, Store};
use rasm_telemetry::metrics;
use rmcp::model::{ClientCapabilitiesBuilder, ElicitationCapability, Implementation, InitializeRequestParams, ProtocolVersion, RootsCapabilities, SamplingCapability};
use rmcp::transport::async_rw::DEFAULT_MAX_LINE_LENGTH;
use serde::de::IgnoredAny;
use serde::{Deserialize, Serialize};
use tempfile::NamedTempFile;
use tokio::sync::{oneshot, watch};
use tokio::{task, time};
use tokio_util::sync::CancellationToken;
use tokio_util::task::{AbortOnDropHandle, TaskTracker};
use tracing::Instrument as _;

use crate::{BUFFER, Binary, Build, Command, Launch, MuxerError, OPENING, Operation, PROTOCOL, Per, Request, ServerKey, ServerState, State, Welcome, digest};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Resolution {
    search: Option<OsString>,
    binary: Option<Binary>,
}

#[derive(Debug, Clone)]
struct Server {
    resolution: Resolution,
    pid: Option<u32>,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
struct Records {
    folder: Utf8PathBuf,
    servers: watch::Receiver<BTreeMap<ServerKey, Server>>,
}

impl Records {
    fn path(&self, command: &Command) -> io::Result<Utf8PathBuf> { Ok(self.folder.join(digest(command)?).with_extension("json")) }
}

impl Store<ServerKey> for Records {
    async fn load(&self, key: &ServerKey) -> io::Result<Option<History>> {
        let held = match fs_err::tokio::read(self.path(&key.0)?).await {
            Ok(held) => held,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error),
        };
        let (command, resolution, history) = rasm_mcp::decode::<(Command, Option<Resolution>, History)>(&held).map_err(io::Error::other)?;
        Ok((command == key.0 && current(&command, resolution.as_ref()).await).then_some(history))
    }

    async fn save(&self, key: &ServerKey, history: History) -> io::Result<()> {
        let resolution = self.servers.borrow().get(key).map(|server| server.resolution.clone());
        let (folder, path, record) = (self.folder.clone(), self.path(&key.0)?, serde_json::to_vec(&(&key.0, resolution, history))?);
        let stored = task::spawn_blocking(move || {
            fs_err::create_dir_all(&folder)?;
            let mut staged = NamedTempFile::new_in(&folder)?;
            staged.write_all(&record)?;
            staged.persist(&path).map(drop).map_err(io::Error::from)
        });
        stored.await?
    }
}

#[derive(derive_more::Debug)]
struct Daemon {
    built: Build,
    started: Timestamp,
    idle: Option<Duration>,
    pool: Pool<ServerKey, Records>,
    sockets: Arc<rasm_process::Sockets>,
    servers: watch::Sender<BTreeMap<ServerKey, Server>>,
    #[debug(skip)]
    memory: Option<Box<dyn Fn() -> BTreeMap<u32, u64> + Send + Sync>>,
    joined: AtomicU64,
    superseded: CancellationToken,
    stopping: CancellationToken,
}

impl Daemon {
    async fn accepted(self: Arc<Self>, stream: Stream) {
        match rasm_ipc::accept::<_, Build, Request>(stream, PROTOCOL, &self.built, OPENING).await {
            Ok(Opened { body: Request::Report, reader: _, mut writer }) =>
                if let Err(error) = rasm_ipc::reply(&mut writer, Ok::<_, Refusal>(Welcome::State(Box::new(self.state())))).await {
                    tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "state report not delivered");
                },
            Ok(Opened { body: Request::Serve(launch), reader, mut writer }) => {
                let Launch { command, per } = *launch;
                let own = match per {
                    Per::Session => Some(self.joined.fetch_add(1, Ordering::Relaxed)),
                    Per::Directory | Per::User => None,
                };
                let key = (command, own);
                let member = self.pool.join(&key, || self.start(&key)).await;
                let served = async {
                    rasm_ipc::reply(&mut writer, Ok::<_, Refusal>(Welcome::Serving)).await.map_err(io::Error::other)?;
                    member.serve(reader, writer).await
                };
                if let Err(error) = served.await {
                    tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "session ended");
                }
                if own.is_some() {
                    self.pool.remove(&key).await;
                }
            }
            Err(error) => {
                if matches!(error, IpcError::Refused(Refusal::Superseded)) {
                    self.superseded.cancel();
                }
                tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "session refused");
            }
        }
    }

    fn start(
        &self,
        key: &ServerKey,
    ) -> (Policy, impl FnMut(CancellationToken) -> BoxFuture<'static, Result<Link<rasm_process::Output, rasm_process::Input, BoxFuture<'static, Exit>>, Exit>> + Send + use<>, tracing::Span) {
        const IDLE: IdleTimeout = IdleTimeout { ratio: 300, floor: Duration::from_mins(1), ceiling: Duration::from_hours(2) };
        const LOGIN: Duration = Duration::from_secs(10);
        const GRACE: Duration = Duration::from_millis(500);
        const TAIL: usize = 8;
        const LINE: u64 = 4 << 10;
        let declared = ClientCapabilitiesBuilder {
            roots: Some(RootsCapabilities::default()),
            sampling: Some(SamplingCapability::default()),
            elicitation: Some(ElicitationCapability::default()),
            ..rmcp::model::ClientCapabilities::builder()
        };
        let policy = Policy {
            client: InitializeRequestParams::new(declared.build(), Implementation::new(env!("CARGO_PKG_NAME"), env!("CARGO_PKG_VERSION")))
                .with_protocol_version(ProtocolVersion::LATEST_WITH_INITIALIZE),
            restart: ExponentialBuilder::new().with_min_delay(Duration::from_secs(1)).with_max_delay(Duration::from_mins(5)).without_max_times(),
            handshake: Duration::from_secs(30),
            probation: Duration::from_secs(2),
            liveness: Some(Liveness { quiet: Duration::from_mins(2), grace: Duration::from_mins(1) }),
            idle: self.idle.map_or(IDLE, |idle| IdleTimeout { ratio: 0, floor: idle, ceiling: idle }),
            line: DEFAULT_MAX_LINE_LENGTH,
            queue: 256,
        };
        let (key, servers, sockets) = (key.clone(), self.servers.clone(), Arc::clone(&self.sockets));
        let span = tracing::info_span!(parent: None, "server", program = %key.0.program.display());
        let searched = |name: &OsString| {
            cfg_select! {
                windows => name.eq_ignore_ascii_case("PATH"),
                _ => name == "PATH",
            }
        };
        let connect = move |stop: CancellationToken| {
            let (key, servers, sockets, (attached, attachment)) = (key.clone(), servers.clone(), Arc::clone(&sockets), oneshot::channel());
            let (resolving, recording) = (key.clone(), servers.clone());
            let mut exited = async move {
                let Command { program: _, arguments, directory, environment, grace } = &resolving.0;
                let grace = grace.unwrap_or(GRACE);
                let login = match rasm_process::login(directory, &sockets, time::Instant::now().checked_add(LOGIN), GRACE, &stop).await {
                    Ok(login) => login,
                    Err(error) => return Report::new(&error).to_string(),
                };
                let environment = Vec::from_iter(iter::chain(login, environment.iter().map(|(name, value)| (OsString::from(name), OsString::from(value)))));
                let search = environment.iter().rfind(|(name, _)| searched(name)).map(|(_, value)| value.clone());
                let (binary, spawned) = match located(&resolving.0, search.clone()).await {
                    Ok((resolved, binary)) => (Some(binary), Ok(resolved)),
                    Err(error) => (None, Err(error)),
                };
                recording.send_modify(|recorded| drop(recorded.insert(resolving.clone(), Server { resolution: Resolution { search, binary }, pid: None })));
                let resolved = match spawned {
                    Ok(resolved) => resolved,
                    Err(error) => return Report::new(&error).to_string(),
                };
                let mut process = tokio::process::Command::new(resolved);
                process.args(arguments).current_dir(directory).env_clear().envs(environment).stderr(Stdio::piped());
                let attach = async |streams| attached.send(streams).map_err(|rasm_process::Streams { id: _, stdin: _, stdout: _, stderr: _ }| io::Error::from(io::ErrorKind::BrokenPipe));
                match rasm_process::run(process, Some(BUFFER), &sockets, None, grace, &stop, attach).await {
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
                servers.send_if_modified(|servers| servers.get_mut(&key).is_some_and(|server| server.pid.replace(streams.id.get()).is_none()));
                let read = |stderr| AbortOnDropHandle::new(task::spawn(rasm_process::tail(stderr, TAIL, LINE, |line| tracing::debug!(line, "server stderr")).in_current_span()));
                let ended = future::join(exited, OptionFuture::from(streams.stderr.map(read)))
                    .inspect(move |_| _ = servers.send_if_modified(|servers| servers.get_mut(&key).and_then(|server| server.pid.take()).is_some()));
                let unread = |error: &task::JoinError| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "server stderr unread");
                let closed = ended
                    .map(move |(status, tail)| Exit { status: status.into(), stderr: tail.transpose().inspect_err(unread).ok().flatten().into_iter().flatten().map(String::into_boxed_str).collect() });
                Ok(Link { reader, writer, closed: closed.boxed() })
            }
            .boxed()
        };
        (policy, connect, span)
    }

    async fn follow(self: Arc<Self>) {
        let due = {
            let members = self.pool.members();
            self.servers.send_if_modified(|servers| servers.extract_if(.., |key, _| !members.contains_key(key)).count() > 0);
            let known = self.servers.borrow();
            let shared = members.iter().filter(|(key, _)| key.1.is_none());
            Vec::from_iter(shared.filter_map(|(key, member)| Some((key.clone(), member.clone(), known.get(key)?.resolution.clone()))))
        };
        for (key, member, held) in due {
            let moved = located(&key.0, held.search.clone())
                .await
                .inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), program = %key.0.program.display(), "server program unread"))
                .is_ok_and(|(_, binary)| held.binary.as_ref() != Some(&binary) && self.servers.borrow().get(&key).is_some_and(|server| server.resolution == held));
            if moved {
                tracing::info!(program = %key.0.program.display(), "server program resolves to another file, server replaced");
                member.replace();
            }
        }
    }

    fn state(&self) -> State {
        let (own, known, readings) = (std::process::id(), self.servers.borrow().clone(), self.memory.as_ref().map_or_default(|read| read()));
        let memory = |pid: u32| readings.get(&pid).copied();
        let reported = |(key, member): (&ServerKey, &rasm_mcp::Proxy)| {
            let (status, server) = (member.status().borrow().clone(), known.get(key));
            let pid = server.and_then(|server| server.pid);
            ServerState {
                program: key.0.program.clone(),
                arguments: key.0.arguments.clone(),
                directory: key.0.directory.clone(),
                binary: server.and_then(|server| server.resolution.binary.clone()),
                phase: status.phase,
                lifecycle: status.profile.as_ref().map(|profile| profile.lifecycle),
                sessions: status.sessions,
                calls: member.in_flight(),
                starts: status.starts,
                failures: status.failures,
                cause: status.cause.clone(),
                start_cost: status.profile.as_ref().map(|profile| profile.cost),
                pid,
                memory: pid.and_then(memory),
            }
        };
        let servers = Vec::from_iter(self.pool.members().iter().map(reported));
        let (sessions, calls) = servers.iter().fold((0_usize, 0_usize), |(sessions, calls), server| (sessions.saturating_add(server.sessions), calls.saturating_add(server.calls)));
        State { pid: own, build: self.built, started: self.started, memory: memory(own), sessions, calls, servers }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn located(command: &Command, search: Option<OsString>) -> Result<(PathBuf, Binary), MuxerError> {
    let (program, directory) = (command.program.clone(), command.directory.clone());
    let read = task::spawn_blocking(move || {
        fs_err::metadata(&directory).map_err(|source| MuxerError::Io { operation: Operation::Directory, source })?;
        let resolved = which::which_in(&program, search, &directory).map_err(|source| MuxerError::Missing { program, source })?;
        let inspected = |source| MuxerError::Io { operation: Operation::Inspect, source };
        let (path, stated) = (fs_err::canonicalize(&resolved).map_err(inspected)?, fs_err::metadata(&resolved).map_err(inspected)?);
        let modified = stated.modified().and_then(|modified| Timestamp::try_from(modified).map_err(io::Error::other)).map_err(inspected)?;
        let id = cfg_select! {
            unix => (stated.dev(), stated.ino()),
            windows => (stated.volume_serial_number(), stated.file_index()),
        };
        Ok((resolved, Binary { path, id, modified }))
    });
    read.await.map_err(|source| MuxerError::Io { operation: Operation::Inspect, source: source.into() })?
}

async fn current(command: &Command, resolution: Option<&Resolution>) -> bool {
    let Some(Resolution { search, binary }) = resolution else { return true };
    let found = located(command, search.clone())
        .await
        .inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), program = %command.program.display(), "server program unread"))
        .ok()
        .map(|(_, found)| found);
    found == *binary
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) async fn serve(endpoint: Endpoint, cache: &Utf8Path, idle: Option<Duration>, built: Build) -> Result<(), MuxerError> {
    const LINGER: Duration = Duration::from_secs(10);
    const SETTLE: Duration = Duration::from_millis(250);
    const FOLLOW: Duration = Duration::from_secs(2);
    const TEMPORARY: &str = "/tmp";
    let mut signals = rasm_cli::signals()?;
    let claim = ExponentialBuilder::new().with_min_delay(Duration::from_millis(1)).with_max_delay(Duration::from_millis(100)).without_max_times().with_total_delay(Some(Duration::from_secs(30)));
    let Some(Instance { listener, held }) = Instance::claim(&endpoint, claim).await? else { return Ok(()) };
    let sockets = rasm_process::Sockets::watch([PathBuf::from(TEMPORARY)]).map_err(|source| MuxerError::Io { operation: Operation::Watch, source })?;
    let files = rlimit::increase_nofile_limit(u64::MAX).inspect_err(|error| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), "open file limit not raised")).ok();
    tracing::info!(pid = std::process::id(), ?built, files, "listening");
    let usable = async |path: PathBuf| {
        let (command, resolution, IgnoredAny) = rasm_mcp::decode::<(Command, Option<Resolution>, IgnoredAny)>(&fs_err::tokio::read(&path).await?).map_err(io::Error::other)?;
        Ok::<_, io::Error>(current(&command, resolution.as_ref()).await)
    };
    let folder = cache.join("servers");
    let records =
        fs_err::tokio::read_dir(&folder).map_ok(|listing| stream::try_unfold(listing, async |mut records| Ok(records.next_entry().await?.map(|entry| (entry, records))))).try_flatten_stream();
    let pruned = records.try_for_each(async |entry| match usable(entry.path()).await {
        Ok(true) => Ok(()),
        Ok(false) => fs_err::tokio::remove_file(entry.path()).await,
        Err(error) => {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server record unreadable, removed");
            fs_err::tokio::remove_file(entry.path()).await
        }
    });
    if let Err(error) = pruned.await {
        tracing::trace!({ EXCEPTION_MESSAGE } = %Report::new(&error), "stored server records not pruned");
    }
    let (servers, own) = (watch::Sender::<BTreeMap<ServerKey, Server>>::default(), std::process::id());
    let watched = servers.subscribe();
    let memory = metrics::process(&*global::meter_provider(), move || Vec::from_iter(watched.borrow().values().filter_map(|server| server.pid).chain([own])));
    let daemon = Arc::new(Daemon {
        built,
        started: Timestamp::now(),
        idle,
        pool: Pool::new(Records { folder, servers: servers.subscribe() }),
        sockets: Arc::new(sockets),
        servers,
        memory: memory.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "process metrics unavailable")).ok().map(|read| Box::new(read) as Box<_>),
        joined: AtomicU64::new(0),
        superseded: CancellationToken::new(),
        stopping: CancellationToken::new(),
    });
    let (tasks, mut unused, mut follow) = (TaskTracker::new(), pin!(time::sleep(LINGER).then(|()| daemon.pool.unused())), time::interval(FOLLOW));
    follow.set_missed_tick_behavior(time::MissedTickBehavior::Skip);
    let reason = loop {
        tokio::select! {
            biased;
            _ = signals.next() => break "signalled",
            () = daemon.superseded.cancelled() => break "a newer build connected",
            () = &mut unused => break "nothing held",
            accepted = listener.accept() => match accepted {
                Ok(stream) => {
                    let session = Arc::clone(&daemon).accepted(stream).instrument(tracing::info_span!(parent: None, "session"));
                    drop(tasks.spawn(daemon.stopping.clone().run_until_cancelled_owned(session)));
                }
                Err(error) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "session not accepted"),
            },
            _ = follow.tick() => drop(tasks.spawn(daemon.stopping.clone().run_until_cancelled_owned(Arc::clone(&daemon).follow()))),
        }
    };
    drop(listener);
    let held = if daemon.superseded.is_cancelled() {
        drop(held);
        tasks.close();
        tokio::select! {
            biased;
            _ = signals.next() => {}
            () = tasks.wait() => {}
        }
        None
    } else {
        Some(held)
    };
    tokio::select! {
        biased;
        _ = signals.next() => {}
        () = daemon.pool.drain(SETTLE) => {}
    }
    daemon.stopping.cancel();
    tasks.close();
    tokio::select! {
        biased;
        _ = signals.next() => {}
        () = tasks.wait().then(|()| daemon.pool.stop()) => {}
    }
    tracing::info!(reason, "stopped");
    drop(held);
    Ok(())
}
