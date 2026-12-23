use core::fmt;
use core::future::ready;
use core::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use core::pin::pin;
use core::time::Duration;
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};
use std::error::Report;
use std::ffi::{OsStr, OsString};
use std::path::Path;
use std::process::Output;
use std::{io, panic};

use camino::{FromPathBufError, Utf8Path, Utf8PathBuf};
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use netstat2::{AddressFamilyFlags, ProtocolFlags, ProtocolSocketInfo, TcpSocketInfo, TcpState};
#[cfg(unix)]
use nix::sys::signal::{Signal, kill};
#[cfg(unix)]
use nix::unistd;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use reqwest::{Client, redirect};
use serde::Deserialize;
use serde_json::{Value, json};
use sysinfo::{Pid, Process, ProcessRefreshKind, ProcessStatus, ProcessesToUpdate, System, UpdateKind};
use tokio::io::AsyncReadExt as _;
use tokio::net::TcpListener;
use tokio::sync::oneshot;
use tokio::{task, time};
use tokio_stream::wrappers::IntervalStream;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use super::executable::{NODE_START, PYTHON_MAIN, find_symbol, inspect_images};
use super::target::{AttachTarget, Start, Target};
use super::{Debugpy, Environment, Invocation, Language, Prepared, merge};
use crate::errors::{DerangError, Fault};
use crate::uxp;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub(crate) enum Liveness {
    Running,
    Stopped,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct ProcessObservation {
    pub(crate) pid: u32,
    started: u64,
    pub(crate) liveness: Liveness,
}

impl ProcessObservation {
    pub(crate) async fn observe(pid: u32) -> Result<Option<Self>, DerangError> {
        let system = processes(vec![Pid::from_u32(pid)], ProcessRefreshKind::nothing()).await?;
        Ok(system.process(Pid::from_u32(pid)).and_then(Self::of))
    }

    fn of(process: &Process) -> Option<Self> {
        let liveness = match process.status() {
            ProcessStatus::Stop | ProcessStatus::Tracing | ProcessStatus::Suspended => Some(Liveness::Stopped),
            ProcessStatus::Zombie | ProcessStatus::Dead => None,
            ProcessStatus::Run
            | ProcessStatus::Waking
            | ProcessStatus::Idle
            | ProcessStatus::Sleep
            | ProcessStatus::Wakekill
            | ProcessStatus::Parked
            | ProcessStatus::LockBlocked
            | ProcessStatus::UninterruptibleDiskSleep
            | ProcessStatus::Unknown(_) => Some(Liveness::Running),
        };
        liveness.map(|liveness| Self { pid: process.pid().as_u32(), started: process.start_time(), liveness })
    }

    pub(crate) async fn refresh(self) -> Result<Option<Self>, DerangError> { Ok(Self::observe(self.pid).await?.filter(|current| current.started == self.started)) }

    pub(crate) async fn current(self) -> Result<Self, DerangError> { self.refresh().await?.ok_or_else(|| Fault::Gone { pid: self.pid }.into()) }

    #[cfg(unix)]
    pub(crate) async fn continued(self) -> Result<Option<Self>, DerangError> {
        match self.refresh().await? {
            Some(held) if held.liveness == Liveness::Stopped => {
                kill(unistd::Pid::from_raw(self.pid.cast_signed()), Signal::SIGCONT).map_err(|source| Fault::Signal { signal: Signal::SIGCONT, pid: self.pid, source })?;
                self.refresh().await
            }
            current => Ok(current),
        }
    }
}

#[derive(Debug)]
pub(crate) struct TargetProcess {
    pub(crate) observation: ProcessObservation,
    folder: Option<Utf8PathBuf>,
    pub(super) executable: Option<Utf8PathBuf>,
    arguments: Vec<OsString>,
    temporary: Utf8PathBuf,
    node_options: Option<String>,
    suspended: bool,
    disabled: Option<&'static str>,
}

impl TargetProcess {
    pub(crate) async fn read(pid: u32) -> Result<Self, DerangError> {
        let refresh = ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_environ(UpdateKind::Always).with_exe(UpdateKind::Always).with_cmd(UpdateKind::Always);
        let system = processes(vec![Pid::from_u32(pid)], refresh).await?;
        let process = system.process(Pid::from_u32(pid)).ok_or(Fault::Gone { pid })?;
        let observation = ProcessObservation::of(process).ok_or(Fault::Gone { pid })?;
        let variable = |name: &str| process.environ().iter().find_map(|entry| entry.to_str()?.strip_prefix(name)?.strip_prefix('='));
        let disabling = ["DOTNET_EnableDiagnostics", "DOTNET_EnableDiagnostics_Debugger", "COMPlus_EnableDiagnostics", "COMPlus_EnableDiagnostics_Debugger"];
        let owned = |path: Option<&Path>| path.and_then(Utf8Path::from_path).map(Utf8Path::to_owned);
        Ok(Self {
            observation,
            folder: owned(process.cwd()),
            executable: owned(process.exe()),
            arguments: process.cmd().to_vec(),
            temporary: variable("TMPDIR").unwrap_or("/tmp/").into(),
            node_options: variable("NODE_OPTIONS").map(str::to_owned),
            suspended: variable("DOTNET_DefaultDiagnosticPortSuspend") == Some("1"),
            disabled: disabling.into_iter().find(|name| variable(name) == Some("0")),
        })
    }

    fn program(&self) -> Option<Cow<'_, Utf8Path>> {
        let executable = self.executable.as_deref()?;
        let hosted = self.arguments.iter().skip(1).filter_map(|argument| argument.to_str().map(Utf8Path::new)).find(|argument| argument.extension() == Some("dll"));
        Some(match (executable.file_stem(), hosted) {
            (Some("dotnet"), Some(assembly)) => self.folder.as_ref().map_or(Cow::Borrowed(assembly), |folder| Cow::Owned(folder.join(assembly))),
            _ => Cow::Borrowed(executable),
        })
    }

    // --- [CORECLR]

    pub(super) async fn debugger_pipe(&self) -> Result<Option<&Utf8Path>, DerangError> {
        let pid = self.observation.pid;
        let existing = async {
            match fs_err::tokio::read_dir(&self.temporary).await {
                Ok(mut entries) => {
                    let prefix = format!("clr-debug-pipe-{pid}-");
                    let names = stream::poll_fn(|context| entries.poll_next_entry(context).map(Result::transpose));
                    let matched = names.try_filter(|entry| ready(entry.file_name().as_encoded_bytes().starts_with(prefix.as_bytes()))).try_next().await?;
                    Ok(matched.map(|_| self.temporary.as_path()))
                }
                Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
                Err(error) => Err(error.into()),
            }
        };
        if self.suspended { Ok(Some(&self.temporary)) } else { existing.await }
    }

    // --- [PYTHON]

    async fn debugpy(&self, environment: &Environment, children: bool) -> Result<SocketAddr, DerangError> {
        const INJECTED: Duration = Duration::from_secs(10);
        let pid = self.observation.pid;
        let inject = async {
            let refused = |cause| DerangError::from(Fault::Debugpy { pid, cause });
            let python = self.executable.as_deref().ok_or_else(|| refused(DebugpyFailure::Unread))?;
            inspect_images(python, |images| images.find(|image| find_symbol(image, &[(PYTHON_MAIN, ())]))).await?.ok_or_else(|| refused(DebugpyFailure::Embedded(python.to_owned())))?;
            let Debugpy { version, site, .. } = environment.debugpy(Some(python)).await?;
            let held = tempfile::Builder::new().prefix("derang-").tempdir_in(&self.temporary)?;
            let folder = Utf8PathBuf::try_from(held.path().to_owned()).map_err(FromPathBufError::into_io_error)?;
            let script = folder.join("inject.py");
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
            let injected = json!({ "site": site, "host": Ipv4Addr::LOCALHOST, "answer": listener.local_addr()?.port(), "folder": folder, "children": children });
            fs_err::tokio::write(&script, format!("{}inject(**json.loads({}))\n", include_str!("../inject.py"), Value::String(injected.to_string()))).await?;
            let executed = "import sys; sys.remote_exec(int(sys.argv[1]), sys.argv[2])";
            self.observation.current().await?;
            let remote = Invocation::new("sudo", ["-n", python.as_str(), "-c", executed, pid.format_into(&mut fmt::NumBuffer::new()), script.as_str()]);
            let Output { status, stderr, .. } = remote.output(environment).await?;
            status.success().ok_or_else(|| {
                let arguments = self.arguments.iter().skip(1).cloned().collect();
                refused(DebugpyFailure::Remote { stderr, executable: python.to_owned(), debugpy: site.join("debugpy"), arguments })
            })?;
            drop(held.keep());
            let answered = async {
                let (mut stream, _) = listener.accept().await?;
                let mut text = String::new();
                stream.read_to_string(&mut text).await.map(|_| text)
            };
            let waited = time::timeout(INJECTED, answered).await;
            let text = waited.map_err(|time::error::Elapsed { .. }| refused(DebugpyFailure::Blocked { pid, executable: python.to_owned(), version, limit: INJECTED }))??;
            match remote.decode(&folder, &text)? {
                InjectionAnswer::Listening(host, port) => Ok(SocketAddr::new(host, port)),
                InjectionAnswer::Listened => self.find_adapter().await?.ok_or_else(|| refused(DebugpyFailure::Unserved)),
                InjectionAnswer::Refused(refusal) => Err(Fault::Injection { pid, refusal }.into()),
            }
        };
        self.find_adapter().await?.map_or_else(|| inject.left_future(), |address| ready(Ok(address)).right_future()).await
    }

    async fn find_adapter(&self) -> Result<Option<SocketAddr>, DerangError> {
        let held = tcp_sockets().await?;
        let local = |tcp: &TcpSocketInfo| SocketAddr::new(tcp.local_addr, tcp.local_port);
        let remote = |tcp: &TcpSocketInfo| SocketAddr::new(tcp.remote_addr, tcp.remote_port);
        let established = || held.iter().filter(|(_, tcp)| tcp.state == TcpState::Established);
        let peers = established().filter(|(pids, tcp)| pids.contains(&self.observation.pid) && tcp.remote_addr.is_loopback()).map(|(_, tcp)| (remote(tcp), local(tcp))).collect::<BTreeSet<_>>();
        let mut adapters =
            established().filter(|(_, tcp)| peers.contains(&(local(tcp), remote(tcp)))).flat_map(|(pids, tcp)| pids.iter().map(|&pid| (Pid::from_u32(pid), local(tcp)))).collect::<BTreeMap<_, _>>();
        let system = processes(adapters.keys().copied().collect(), ProcessRefreshKind::nothing().with_cmd(UpdateKind::Always)).await?;
        adapters.retain(|&pid, _| matches!(system.process(pid).map(Process::cmd), Some([_, package, flag, ..]) if flag == "--for-server" && Path::new(package).ends_with("debugpy/adapter")));
        Ok(held.iter().filter(|(_, tcp)| tcp.state == TcpState::Listen).find_map(|(pids, tcp)| {
            let listener = local(tcp);
            pids.iter().any(|&pid| adapters.get(&Pid::from_u32(pid)).is_some_and(|&server| server != listener)).then_some(listener)
        }))
    }

    // --- [NODE]

    async fn inspector(&self, environment: &Environment) -> Result<(SocketAddr, Option<&'static str>), DerangError> {
        let client = Client::builder().no_proxy().redirect(redirect::Policy::none()).timeout(Duration::from_millis(250)).build().map_err(io::Error::other)?;
        let existing = self.listeners().await?;
        match Self::inspection(&client, existing.iter().copied()).await {
            Some(address) => Ok((address, None)),
            None => {
                const OPENED: Duration = Duration::from_secs(5);
                let pid = self.observation.pid;
                let refused = |cause| DerangError::from(Fault::Inspector { pid, cause });
                let disabled = |argument: &OsStr| matches!(argument.to_str(), Some("--disable-sigusr1" | "--disable_sigusr1"));
                let options = self.node_options.iter().flat_map(|options| options.split_ascii_whitespace()).map(|option| OsStr::new(option.trim_matches('"')));
                (!self.arguments.iter().map(OsString::as_os_str).chain(options).any(disabled)).ok_or_else(|| refused(InspectorFailure::Disabled))?;
                let executable = self.executable.as_deref().ok_or_else(|| refused(InspectorFailure::Executable))?;
                let node = inspect_images(executable, |images| images.find(|image| find_symbol(image, &[(NODE_START, ())]))).await?;
                node.ok_or_else(|| refused(InspectorFailure::Executable))?;
                self.observation.current().await?;
                Invocation::new("node", ["-e", format!("process._debugProcess({pid})").as_str()]).run(environment).await?;
                let probes = IntervalStream::new(time::interval(Duration::from_millis(100)))
                    .then(|_| self.listeners())
                    .and_then(|listeners| Self::inspection(&client, (&listeners - &existing).into_iter()).map(Ok));
                let opened = time::timeout(OPENED, pin!(probes.try_filter_map(|found| ready(Ok(found)))).try_next()).await;
                let address = opened.map_err(|_| refused(InspectorFailure::Unanswered { limit: OPENED }))??.ok_or_else(|| refused(InspectorFailure::Unanswered { limit: OPENED }))?;
                Ok((address, Some("setImmediate(() => process.getBuiltinModule('node:inspector').close())")))
            }
        }
    }

    async fn listeners(&self) -> Result<BTreeSet<SocketAddr>, DerangError> {
        let local = |tcp: TcpSocketInfo| {
            let address = match tcp.local_addr {
                IpAddr::V4(address) if address.is_unspecified() => Ipv4Addr::LOCALHOST.into(),
                IpAddr::V6(address) if address.is_unspecified() => Ipv6Addr::LOCALHOST.into(),
                address => address,
            };
            (tcp.state == TcpState::Listen && address.is_loopback()).then(|| SocketAddr::new(address, tcp.local_port))
        };
        let (owned, foreign): (BTreeSet<_>, BTreeSet<_>) = tcp_sockets().await?.into_iter().filter_map(|(pids, tcp)| Some((local(tcp)?, pids))).partition_map(|(address, pids)| match &pids {
            deref!([pid]) if *pid == self.observation.pid => Either::Left(address),
            _ => Either::Right(address),
        });
        Ok(&owned - &foreign)
    }

    async fn inspection(client: &Client, addresses: impl Iterator<Item = SocketAddr>) -> Option<SocketAddr> {
        let discover = async |address: SocketAddr| -> Result<Option<SocketAddr>, reqwest::Error> {
            let targets = client.get(format!("http://{address}/json/list")).send().await?.error_for_status()?.json::<Vec<InspectorTarget>>().await?;
            Ok(targets.iter().any(|target| matches!(target, InspectorTarget::Node)).then_some(address))
        };
        let found = stream::iter(addresses).map(discover).buffer_unordered(8).filter_map(|answer| {
            ready(match answer {
                Ok(target) => target,
                Err(error) => {
                    tracing::trace!({ EXCEPTION_MESSAGE } = %Report::new(error), "listener did not return a Node inspector");
                    None
                }
            })
        });
        pin!(found).next().await
    }
}

#[derive(Debug, derive_more::Display)]
pub(crate) enum DebugpyFailure {
    #[display("its executable unread")]
    Unread,
    #[display("{_0} defines and imports no Py_BytesMain, so it embeds Python; call debugpy.listen((\"127.0.0.1\", 5678)) inside it, then attach by address")]
    Embedded(Utf8PathBuf),
    #[display(
        "sudo -n sys.remote_exec failed: {}; restart it as {executable} {debugpy} --listen 127.0.0.1:5678 {}, then attach by address 127.0.0.1:5678",
        String::from_utf8_lossy(stderr).trim(),
        arguments.iter().map(|argument| argument.display()).format(" ")
    )]
    Remote { stderr: Vec<u8>, executable: Utf8PathBuf, debugpy: Utf8PathBuf, arguments: Vec<OsString> },
    #[display(
        "no thread of it ran Python within {} s; read its stacks with sample {pid}{}",
        limit.as_secs(),
        fmt::from_fn(|text| match version {
            (3, 15..) | (4.., _) => write!(text, " or {executable} -m profiling.sampling dump -a {pid}"),
            (..=2, _) | (3, ..=14) => Ok(()),
        })
    )]
    Blocked { pid: u32, executable: Utf8PathBuf, version: (u8, u8), limit: Duration },
    #[display("debugpy is already listening, but its address could not be resolved. Attach by the address returned by debugpy.listen")]
    Unserved,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "lowercase")]
enum InjectionAnswer {
    Listening(IpAddr, u16),
    Listened,
    Refused(String),
}

#[derive(Debug, derive_more::Display)]
pub(crate) enum InspectorFailure {
    #[display("SIGUSR1 activation disabled; restart it under --inspect=127.0.0.1:<port> on a free port, then attach by that address")]
    Disabled,
    #[display("its executable is not a recognized Node runtime")]
    Executable,
    #[display("no answer within {} s of SIGUSR1. Check the process's inspector settings and port, or start it with --inspect=127.0.0.1:0 and attach by the printed address", limit.as_secs())]
    Unanswered { limit: Duration },
}

#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
enum InspectorTarget {
    Node,
    #[serde(other)]
    Other,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONFIGURATION]

impl AttachTarget {
    pub(crate) async fn prepare(
        &self,
        start: &Start<Target>,
        caller: &Utf8Path,
        process: Option<&TargetProcess>,
        tracker: &TaskTracker,
        spawned: &TaskTracker,
        tools: &uxp::DeveloperTools,
        quit: &CancellationToken,
    ) -> Result<Prepared, DerangError> {
        let (folder, binary) = match self {
            Self::Pid(pid) => {
                let process = process.ok_or(Fault::Gone { pid: *pid })?;
                (process.folder.clone(), process.program())
            }
            Self::Wait(program) | Self::Core { program, .. } => (program.parent().map(Utf8Path::to_owned), Some(Cow::Borrowed(program.as_path()))),
            Self::Uxp(built) => {
                let folder = match uxp::script_host(built) {
                    uxp::Entry::Script { folder, .. } => folder.to_owned(),
                    uxp::Entry::Plugin => built.clone(),
                };
                (Some(folder), None)
            }
            Self::Address(_) | Self::Websocket(_) | Self::Specifier(_) => (None, None),
        };

        let mut environment = Environment::of(start.cwd.clone().or(folder), caller).await?;
        let (language, native, running) = (start.language, start.language.profile().native, !start.stop_on_entry);
        let inspected = |address: SocketAddr| json!({ "continueOnAttach": running, "address": address.ip(), "port": address.port() });
        let connected = |address: SocketAddr| json!({ "connect": { "host": address.ip(), "port": address.port() }, "pathMappings": [{ "localRoot": "/", "remoteRoot": "/" }] });

        let (address, release, specific) = match (self, process) {
            (Self::Pid(_), Some(process)) if language == Language::Javascript => {
                let (address, release) = process.inspector(&environment).await?;
                Ok((None, release, inspected(address)))
            }
            (Self::Websocket(opened), _) if language == Language::Javascript => Ok((None, None, json!({ "continueOnAttach": running, "websocketAddress": opened }))),
            (Self::Uxp(target), _) if language == Language::Javascript => {
                let (notify, opened) = oneshot::channel();
                tracker.spawn(spawned.track_future(uxp::attach(target.clone(), tools.clone(), quit.clone(), notify)));
                let served = opened.await.map_err(|oneshot::error::RecvError { .. }| uxp::UxpError::Closed).flatten().map_err(Fault::from)?;
                Ok((None, None, json!({ "continueOnAttach": running, "websocketAddress": format!("ws://{served}") })))
            }
            (Self::Address(address), _) if language == Language::Javascript => Ok((None, None, inspected(*address))),
            (Self::Pid(_), Some(process)) if language == Language::Python => {
                let address = process.debugpy(&environment, start.children).await?;
                Ok((Some(address), None, connected(address)))
            }
            (Self::Address(address), _) if language == Language::Python => Ok((Some(*address), None, connected(*address))),
            (Self::Address(address), _) if native => Ok((Some(*address), None, json!({}))),
            (Self::Pid(pid), Some(process)) if language == Language::Dotnet => {
                let unpiped = || Fault::Pipe { pid: *pid, folder: process.temporary.clone(), disabled: process.disabled };
                environment.variables.insert("TMPDIR".into(), process.debugger_pipe().await?.ok_or_else(unpiped)?.as_os_str().into());
                Ok((None, None, json!({ "processId": pid })))
            }
            (Self::Pid(pid), _) if native => Ok((None, None, json!({ "pid": pid }))),
            (Self::Wait(program), _) if native => Ok((None, None, json!({ "program": program, "waitFor": true }))),
            (Self::Core { core, program }, _) if language == Language::Rust =>
                Ok((None, None, json!({ "targetCreateCommands": [format!("target create --core {core:?} {program:?}")], "processCreateCommands": [] }))),
            (Self::Core { core, program }, _) if native => Ok((None, None, json!({ "coreFile": core, "program": program }))),
            (Self::Specifier(specifier), _) if language == Language::Extendscript => Ok((None, None, json!({ "specifier": specifier }))),
            (unattached @ (Self::Pid(_) | Self::Address(_) | Self::Websocket(_) | Self::Uxp(_) | Self::Specifier(_) | Self::Wait(_) | Self::Core { .. }), _) =>
                Err(Fault::Unsupported { language, target: unattached.into() }),
        }?;

        let mut prepared = super::configuration::adapter(start, environment, core::iter::empty(), None, binary.as_deref(), address, merge(specific, &[json!({ "request": "attach" })])).await?;
        prepared.adapter.release = release;
        Ok(prepared)
    }
}

// --- [SYSTEM_QUERIES]

async fn processes(pids: Vec<Pid>, refresh: ProcessRefreshKind) -> Result<System, DerangError> {
    let refreshed = task::spawn_blocking(move || {
        let mut system = System::new().map_err(io::Error::other)?;
        system.refresh_processes_specifics(ProcessesToUpdate::Some(&pids), true, refresh);
        Ok::<_, io::Error>(system)
    });
    Ok(refreshed.await.unwrap_or_else(|joined| panic::resume_unwind(joined.into_panic()))?)
}

async fn tcp_sockets() -> Result<Vec<(Vec<u32>, TcpSocketInfo)>, DerangError> {
    let listed = task::spawn_blocking(|| {
        let listed = netstat2::iterate_sockets_info(AddressFamilyFlags::IPV4 | AddressFamilyFlags::IPV6, ProtocolFlags::TCP).map_err(io::Error::other)?;
        let read = listed.filter_map(|socket| socket.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "socket closed while read")).ok());
        let tcp = read.filter_map(|socket| match socket.protocol_socket_info {
            ProtocolSocketInfo::Tcp(tcp) => Some((socket.associated_pids, tcp)),
            ProtocolSocketInfo::Udp(_) => None,
        });
        Ok::<_, io::Error>(tcp.collect())
    });
    Ok(listed.await.unwrap_or_else(|joined| panic::resume_unwind(joined.into_panic()))?)
}
